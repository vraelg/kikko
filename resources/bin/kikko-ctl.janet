#!/usr/bin/env janet
# resources/bin/kikko-ctl.janet
# =============================================================================
# Kikko Workstation Control Center, SSH/SFTP Airlock & Sandbox VM Fleet CLI
# =============================================================================
# Unified Janet multicall program (compiled into static-PIE `musl` `kikko-sys-cli`):
#   - `kikko-ctl`  : Interactive monochrome `fzf` TUI & workstation CLI
#   - `kikko-ssh`  : Full admin SSH + chrooted SFTP airlock (`sshd.service`)
#   - `kikko-sftp` : Strict chrooted SFTP-only dropbox (`sshd-sftp.service`)
#   - `ai-vm-ctl`  : Sandbox Guest VM lifecycle (`list`, `start`, `stop`,
#                    `restart`, `restart-updated`, `status`, `logs`) &
#                    shared namespace/shorthand `resolve-vm` resolver
#
# Security & Data-Format Invariants:
#   - Zero `os/getenv` configuration loading (immune to `doas keepenv`)
#   - Root-owned `0644` `/etc/kikko/ctl.jdn` verified via `fstat(2)` + C `parser/new` + schema check
#   - Direct kernel `NETLINK_NETFILTER` `nf_tables` set codec in memory-safe Janet
#     over raw `AF_NETLINK` C socket transport (zero `libmnl`/`libnftnl` or `nft` CLI)
#   - Tab-delimited `fzf --delimiter=\t --with-nth=2` (zero `"|"` string slicing)
# =============================================================================

(defn- sys-fn
  [kw]
  (when-let [st (dyn :kikko-cli-sys)]
    (get st kw)))

(defn- file-stat
  [p &opt nofollow]
  (if-let [f (sys-fn :file-stat)]
    (f p (truthy? nofollow))
    (when-let [st (if nofollow (os/lstat p) (os/stat p))]
      {:type (get st :mode)
       :uid (get st :uid 0)
       :gid (get st :gid 0)
       :mode (get st :int-permissions 8r644)
       :size (get st :size 0)})))

(defn- file-exists?
  [p]
  (def st (file-stat p))
  (and (not (nil? st)) (= (get st :type) :file)))

(defn- dir-exists?
  [p]
  (def st (file-stat p))
  (and (not (nil? st)) (= (get st :type) :directory)))

(defn- executable-file?
  [p]
  (def st (file-stat p))
  (and (not (nil? st))
       (= (get st :type) :file)
       (not= (band (get st :mode 0) 8r111) 0)))

(defn- run-capture
  "Run `argv` without a shell, returning `{:exit-code :stdout :stderr}`."
  [argv]
  (try
    (do
      (def proc (os/spawn argv :p {:out :pipe :err :pipe}))
      (var out-str "")
      (var err-str "")
      (ev/gather
        (do (set out-str (or (:read (get proc :out) :all) "")))
        (do (set err-str (or (:read (get proc :err) :all) ""))))
      (:close (get proc :out))
      (:close (get proc :err))
      (def code (os/proc-wait proc))
      {:exit-code code :stdout (string out-str) :stderr (string err-str)})
    ([err]
      {:exit-code 127 :stdout "" :stderr (string err)})))

(defn- run-capture-stdin
  "Run `argv` without a shell, piping `stdin-str` concurrently with draining stdout/stderr."
  [argv stdin-str]
  (try
    (do
      (def proc (os/spawn argv :p {:in :pipe :out :pipe :err :pipe}))
      (var out-str "")
      (var err-str "")
      (ev/gather
        (do
          (try (:write (get proc :in) stdin-str) ([_] nil))
          (try (:close (get proc :in)) ([_] nil)))
        (do (set out-str (or (:read (get proc :out) :all) "")))
        (do (set err-str (or (:read (get proc :err) :all) ""))))
      (:close (get proc :out))
      (:close (get proc :err))
      (def code (os/proc-wait proc))
      {:exit-code code :stdout (string out-str) :stderr (string err-str)})
    ([err]
      {:exit-code 127 :stdout "" :stderr (string err)})))

(defn- run-interactive
  "Run `argv` attached directly to the current TTY."
  [argv]
  (try
    (os/execute argv :p)
    ([err]
      (eprint "kikko-ctl: failed to execute " (first argv) ": " err)
      1)))

(defn- current-euid
  []
  (if-let [f (sys-fn :euid)]
    (f)
    (let [r (run-capture ["id" "-u"])]
      (if (= (get r :exit-code) 0)
        (or (scan-number (string/trim (get r :stdout))) 1000)
        1000))))

(defn- root?
  []
  (= (current-euid) 0))

(defn format-timestamp-compact
  "Format a Janet `(os/date)` struct (`0`-indexed `:month` and `:month-day`) as `YYYYMMDD-HHMMSS`."
  [d]
  (string/format "%04d%02d%02d-%02d%02d%02d"
                 (get d :year 1970)
                 (+ 1 (get d :month 0))
                 (+ 1 (get d :month-day 0))
                 (get d :hours 0)
                 (get d :minutes 0)
                 (get d :seconds 0)))

(defn split-parent-and-leaf
  "Split a canonical absolute path (e.g. `\"/var/lib/ai-vms/ux\"` or `\"/.snapshots\"`)
   into `[parent-dir leaf]`, returning `nil` on root, relative, trailing-slash, or `..` paths."
  [abs-path]
  (when (or (not (string? abs-path))
            (<= (length abs-path) 1)
            (not (string/has-prefix? "/" abs-path))
            (string/has-suffix? "/" abs-path))
    (break nil))
  (var last-slash 0)
  (for i 0 (length abs-path)
    (when (= (get abs-path i) (chr "/"))
      (set last-slash i)))
  (def parent (if (= last-slash 0) "/" (string/slice abs-path 0 last-slash)))
  (def leaf (string/slice abs-path (+ last-slash 1)))
  (if (or (= leaf "") (= leaf ".") (= leaf "..") (>= (length leaf) 255))
    nil
    [parent leaf]))

(defn- bch-subvol-create!
  "Create a new `bcachefs` subvolume at `abs-path` via direct kernel `BCH_IOCTL_SUBVOLUME_CREATE`."
  [abs-path &opt opts]
  (def parts (split-parent-and-leaf abs-path))
  (when (nil? parts)
    (break {:ok false :errno 22 :error (string "invalid subvolume path: " abs-path)}))
  (def [parent leaf] parts)
  (if-let [f (sys-fn :bch-subvol-create)]
    (f parent leaf (or opts {}))
    {:ok false :errno 38 :error "missing :kikko-cli-sys bch-subvol-create substrate"}))

(defn- bch-subvol-snapshot!
  "Create a `bcachefs` CoW subvolume snapshot `src-path` -> `dst-path` via `BCH_IOCTL_SUBVOLUME_CREATE`."
  [src-path dst-path &opt opts]
  (def parts (split-parent-and-leaf dst-path))
  (when (or (nil? parts) (not (string? src-path)) (= src-path ""))
    (break {:ok false :errno 22 :error "invalid snapshot source or destination path"}))
  (def [parent leaf] parts)
  (def merged (merge (or opts {}) {:src-path src-path}))
  (if-let [f (sys-fn :bch-subvol-create)]
    (f parent leaf merged)
    {:ok false :errno 38 :error "missing :kikko-cli-sys bch-subvol-create substrate"}))

(defn- bch-subvol-destroy!
  "Destroy an existing `bcachefs` subvolume or snapshot at `abs-path` via `BCH_IOCTL_SUBVOLUME_DESTROY`."
  [abs-path &opt opts]
  (def parts (split-parent-and-leaf abs-path))
  (when (nil? parts)
    (break {:ok false :errno 22 :error (string "invalid subvolume path: " abs-path)}))
  (def [parent leaf] parts)
  (if-let [f (sys-fn :bch-subvol-destroy)]
    (f parent leaf (or opts {}))
    {:ok false :errno 38 :error "missing :kikko-cli-sys bch-subvol-destroy substrate"}))

(defn- bch-subvol-rollback!
  "Crash-safely restore `base-dir/target-leaf` from `ckpt-dir/ckpt-leaf` via `:bch-subvol-rollback`."
  [base-dir ckpt-dir target-leaf ckpt-leaf &opt opts]
  (if-let [f (sys-fn :bch-subvol-rollback)]
    (f base-dir ckpt-dir target-leaf ckpt-leaf (or opts {}))
    {:ok false :errno 38 :error "missing :kikko-cli-sys bch-subvol-rollback substrate"}))

(defn rollback-state-allowed?
  "Return true only when a systemd VM unit is completely stopped (`inactive` or `failed`)."
  [state]
  (or (= state "inactive") (= state "failed")))

(defn- qmp-live-bch-snapshot!
  "Execute a signal-masked live QEMU QMP `stop` + VirtIO queue drain + `BCH_IOCTL_SUBVOLUME_CREATE` + `cont`."
  [qmp-sock parent-dir dst-leaf src-path &opt opts]
  (if-let [f (sys-fn :qmp-live-bch-snapshot)]
    (f qmp-sock parent-dir dst-leaf src-path (or opts {}))
    {:ok false :errno 38 :live true :resumed true :pause-ms 0 :error "missing :kikko-cli-sys qmp-live-bch-snapshot substrate"}))

(defn- ch-live-bch-snapshot!
  "Execute a signal-masked live Cloud Hypervisor HTTP/1.1 `vm.pause` + `BCH_IOCTL_SUBVOLUME_CREATE` + `vm.resume`."
  [ch-api-sock parent-dir dst-leaf src-path &opt opts]
  (if-let [f (sys-fn :ch-live-bch-snapshot)]
    (f ch-api-sock parent-dir dst-leaf src-path (or opts {}))
    {:ok false :errno 38 :live true :resumed true :pause-ms 0 :error "missing :kikko-cli-sys ch-live-bch-snapshot substrate"}))

# =============================================================================
# 0. STRICT `/etc/kikko/ctl.jdn` PARSER, SCHEMA VALIDATOR & PRIVILEGE-SAFE LOADER
# =============================================================================

(def- default-ctl-jdn-path "/etc/kikko/ctl.jdn")

(defn- sanitize-jdn-ast
  "Verify `node` contains strictly inert JDN data types (no symbols/functions)
   and normalize bracketed/paren tuples to standard tuples."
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
  "Strictly parse a single inert JDN document using `libjanet.a`'s C parser (`parser/new`)
   with zero code evaluation and zero `json.janet` PEG compilation."
  [raw-bytes]
  (when (not (bytes? raw-bytes))
    (error "expected byte string"))
  (def p (parser/new))
  (parser/consume p raw-bytes)
  (when-let [perr (parser/error p)]
    (error perr))
  (parser/eof p)
  (when-let [perr (parser/error p)]
    (error perr))
  (when (not (parser/has-more p))
    (error "empty JDN document"))
  (def root (parser/produce p))
  (when (parser/has-more p)
    (error "unexpected trailing JDN form"))
  (sanitize-jdn-ast root))

(defn- non-empty-str?
  [v]
  (and (string? v) (not= v "")))

(defn- abs-path-str?
  [v]
  (and (non-empty-str? v) (string/has-prefix? "/" v)))

(defn validate-ctl-config
  "Validate a decoded `/etc/kikko/ctl.jdn` struct, returning `[:ok normalized]` or `[:err reason]`."
  [raw]
  (when (not (or (table? raw) (struct? raw)))
    (break [:err "ctl.jdn root must be a JDN struct"]))
  (when (not= (get raw :schemaVersion) 1)
    (break [:err (string "unsupported ctl.jdn schemaVersion: " (describe (get raw :schemaVersion)))]))

  (each req-kw [:hostName :privCmd :targetDisk :devWorkspacesDir
                :sftpUploadDir :etcKikkoDir :runDir :defaultVmId :vmRangeLabel]
    (when (not (non-empty-str? (get raw req-kw)))
      (break [:err (string "ctl.jdn missing or empty string field :" req-kw)])))

  (each abs-kw [:targetDisk :devWorkspacesDir :sftpUploadDir :etcKikkoDir :runDir]
    (when (not (abs-path-str? (get raw abs-kw)))
      (break [:err (string "ctl.jdn field :" abs-kw " must be an absolute path")])))

  (def priv-cmd (get raw :privCmd))
  (when (not (or (= priv-cmd "sudo")
                 (= priv-cmd "doas")
                 (string/has-prefix? "/run/wrappers/bin/" priv-cmd)
                 (string/has-prefix? "/nix/store/" priv-cmd)))
    (break [:err (string "ctl.jdn invalid privCmd '" priv-cmd "'")]))

  (def port (get raw :sshPort))
  (when (not (and (number? port) (= port (math/floor port)) (>= port 1) (<= port 65535)))
    (break [:err (string "ctl.jdn invalid sshPort: " (describe port))]))

  (when (not (boolean? (get raw :disableIpv6)))
    (break [:err "ctl.jdn :disableIpv6 must be a boolean"]))

  (def luks-sec (get raw :luksRootSectorSize))
  (when (not (or (= luks-sec 512) (= luks-sec 4096)))
    (break [:err (string "ctl.jdn invalid luksRootSectorSize: " (describe luks-sec))]))

  (def minimal-host? (truthy? (get raw :minimal false)))
  (def has-vms?
    (if (boolean? (get raw :hasVms))
      (get raw :hasVms)
      (not minimal-host?)))
  (def raw-vms (get raw :vms))
  (when (not (and (indexed? raw-vms) (or (not has-vms?) minimal-host? (>= (length raw-vms) 1))))
    (break [:err "ctl.jdn :vms must be a non-empty tuple"]))

  (def vms @[])
  (def vm-ids @[])
  (def vm-by-id @{})
  (each v raw-vms
    (when (not (and (or (table? v) (struct? v))
                    (non-empty-str? (get v :id))
                    (non-empty-str? (get v :name))
                    (string? (get v :description))
                    (non-empty-str? (get v :profileKey))))
      (break [:err "ctl.jdn :vms entry missing required string fields (:id, :name, :description, :profileKey)"]))
    (def id (get v :id))
    (def entry {:id id
                :role (get v :name)
                :desc (get v :description)
                :profile-key (get v :profileKey)})
    (array/push vms entry)
    (array/push vm-ids id)
    (put vm-by-id id entry))
  # Guard early `break` inside `each` above (which exits `each`, not `validate-ctl-config`)
  (when (not= (length vms) (length raw-vms))
    (break [:err "ctl.jdn :vms entry missing required string fields (:id, :name, :description, :profileKey)"]))

  (def raw-apps (get raw :appAliases))
  (when (not (and (indexed? raw-apps) (all non-empty-str? raw-apps)))
    (break [:err "ctl.jdn :appAliases must be a tuple of non-empty strings"]))

  (def raw-bins (get raw :bins))
  (when (not (and (or (table? raw-bins) (struct? raw-bins))
                  (all (fn [[k v]]
                         (and (or (keyword? k) (non-empty-str? k))
                              (not= (string k) "")
                              (abs-path-str? v)))
                       (pairs raw-bins))))
    (break [:err "ctl.jdn :bins must be a struct of absolute string paths"]))
  (def bins-map @{})
  (eachp [k v] raw-bins
    (put bins-map (string k) v))

  (def vm-state-dir (or (get raw :vmBaseStateDir) "/var/lib/ai-vms"))
  (when (not (abs-path-str? vm-state-dir))
    (break [:err "ctl.jdn field :vmBaseStateDir must be an absolute path"]))

  (def raw-st (get raw :storage))
  (when (and (not (nil? raw-st)) (not (or (table? raw-st) (struct? raw-st))))
    (break [:err "ctl.jdn :storage must be a struct when present"]))
  (def st-obj (or raw-st {}))
  (def storage-cfg
    {:filesystem              (or (get st-obj :filesystem) "bcachefs")
     :checkpoint-backend      (or (get st-obj :checkpointBackend) "bcachefs-subvol")
     :supports-root-snapshots (if (nil? (get st-obj :supportsRootSnapshots))
                                true
                                (truthy? (get st-obj :supportsRootSnapshots)))
     :zfs-root-dataset        (or (get st-obj :zfsRootDataset) "")})

  (def dnscrypt-base-toml (or (get raw :dnscryptBaseToml) ""))
  (when (and (not= dnscrypt-base-toml "") (not (abs-path-str? dnscrypt-base-toml)))
    (break [:err "ctl.jdn field :dnscryptBaseToml must be empty or an absolute path"]))

  (def nft-fam-str (or (get raw :nftFamily) "inet"))
  [:ok @{:host-name (get raw :hostName)
         :priv-cmd priv-cmd
         :ssh-port (string port)
         :ssh-port-num port
         :ssh-use-pam (truthy? (get raw :sshUsePam false))
         :enableWifi (if (boolean? (get raw :enableWifi)) (get raw :enableWifi) true)
         :airgap (truthy? (get raw :airgap false))
         :minimal minimal-host?
         :hasVms has-vms?
         :tmp-noexec (if (nil? (get raw :tmpNoexec)) true (truthy? (get raw :tmpNoexec)))
         :disable-ipv6 (get raw :disableIpv6)
         :isolate-vm-uids (truthy? (get raw :isolateVmUids false))
         :dnscrypt-base-toml dnscrypt-base-toml
         :nft-family (if (= nft-fam-str "ip") 2 1)
         :target-disk (get raw :targetDisk)
         :luks-root-sector-size luks-sec
         :storage storage-cfg
         :vm-base-state-dir vm-state-dir
         :dev-workspaces-dir (get raw :devWorkspacesDir)
         :sftp-upload-dir (get raw :sftpUploadDir)
         :etc-kikko-dir (get raw :etcKikkoDir)
         :run-dir (get raw :runDir)
         :default-vm-id (get raw :defaultVmId)
         :vm-range-label (get raw :vmRangeLabel)
         :vms (tuple ;vms)
         :vm-ids (tuple ;vm-ids)
         :vm-by-id vm-by-id
         :app-aliases (tuple ;raw-apps)
         :bins (table/to-struct bins-map)}])

(defn- ckpt-backend-of
  [cfg]
  (get-in cfg [:storage :checkpoint-backend] "bcachefs-subvol"))

(defn- read-trusted-ctl-jdn-bytes
  [path]
  (if (= path default-ctl-jdn-path)
    (if-let [rf (sys-fn :read-root-file)]
      (do
        # Verify parent directories `/etc` and `/etc/kikko` are root-owned and non-writable
        (each d ["/etc" "/etc/kikko"]
          (def dst (file-stat d))
          (when (or (nil? dst)
                    (not= (get dst :type) :directory)
                    (not= (get dst :uid) 0)
                    (not= (band (get dst :mode 0) 8r022) 0))
            (eprint "kikko-ctl: refusing " path " because directory " d " is missing, non-root, or group/world-writable")
            (os/exit 1)))
        (def content (rf path))
        (when (nil? content)
          (eprint "kikko-ctl: failed to read root-owned non-writable " path)
          (os/exit 1))
        content)
      (do
        (when (not (file-exists? path))
          (eprint "kikko-ctl: configuration file not found: " path)
          (os/exit 1))
        (def st (file-stat path))
        (when (or (not= (get st :uid 0) 0)
                  (not= (band (get st :mode 0) 8r022) 0))
          (eprint "kikko-ctl: refusing untrusted " path " (expected uid 0 and non-group/world-writable mode)")
          (os/exit 1))
        (slurp path)))
    (do
      (when (root?)
        (eprint "kikko-ctl: --ctl-jdn override is forbidden when running as root (euid 0)")
        (os/exit 2))
      (when (not (file-exists? path))
        (eprint "kikko-ctl: --ctl-jdn file not found: " path)
        (os/exit 1))
      (slurp path))))

(defn- load-ctl-jdn
  [path]
  (def raw-bytes (read-trusted-ctl-jdn-bytes path))
  (def decoded
    (try
      (parse-jdn raw-bytes)
      ([err]
        (eprint "kikko-ctl: malformed JDN in " path ": " err)
        (os/exit 1))))
  (def [tag res] (validate-ctl-config decoded))
  (when (= tag :err)
    (eprint "kikko-ctl: invalid " path ": " res)
    (os/exit 1))
  (put res :custom-ctl-jdn? (not= path default-ctl-jdn-path))
  res)

(defn- resolve-trusted-system-bin
  "Resolve `name` strictly inside root-owned system binary directories (never caller `PATH`)."
  [name]
  (if (string/has-prefix? "/" name)
    name
    (or (find executable-file?
              [(string "/run/wrappers/bin/" name)
               (string "/run/current-system/sw/bin/" name)
               (string "/usr/bin/" name)
               (string "/bin/" name)])
        (string "/run/current-system/sw/bin/" name))))

(defn- bin-of
  "Resolve a tool binary from `cfg`'s `bins` map; when `euid == 0`, never fall back to caller `PATH`."
  [cfg key fallback]
  (def cand (get-in cfg [:bins key]))
  (if (and (string? cand) (string/has-prefix? "/" cand) (executable-file? cand))
    cand
    (if (root?)
      (resolve-trusted-system-bin fallback)
      fallback)))

(defn- priv-bin-of
  "Resolve `/run/wrappers/bin/{sudo,doas}` directly so privilege escalation never trusts caller `PATH`."
  [cfg]
  (def p (get cfg :priv-cmd))
  (if (string/has-prefix? "/" p)
    p
    (let [wrapper (string "/run/wrappers/bin/" p)]
      (if (executable-file? wrapper) wrapper p))))

(defn- self-ctl-bin
  [cfg]
  (bin-of cfg "kikkoCtl" "/run/current-system/sw/bin/kikko-ctl"))

(defn- reexec-as-root
  "Escalate once via `/run/wrappers/bin/{doas,sudo}` into `kikko-ctl --mode=<mode>`."
  [cfg mode sub-args]
  (when (get cfg :custom-ctl-jdn?)
    (eprint "kikko-ctl: refusing automatic root escalation with non-default --ctl-jdn")
    (os/exit 2))
  (def argv @[(priv-bin-of cfg) (self-ctl-bin cfg) (string "--mode=" mode)])
  (array/concat argv sub-args)
  (os/exit (run-interactive argv)))

# Upper bound on airlock window durations: 365 days in ms (exact IEEE-754 integer & kernel jiffies)
(def- max-duration-ms 31536000000)

(defn duration-to-ms
  "Convert a validated duration string (`30m`, `1h`, `90s`, `2d`, or bare seconds, up to `365d`) into integer milliseconds."
  [dur]
  (when (or (not (string? dur))
            (> (length dur) 12)
            (nil? (peg/match '(* (range "19") (any (range "09")) (? (set "smhd")) -1) dur)))
    (break nil))
  (def last-ch (get dur (- (length dur) 1)))
  (def [num-str mult-ms]
    (case last-ch
      (chr "s") [(string/slice dur 0 (- (length dur) 1)) 1000]
      (chr "m") [(string/slice dur 0 (- (length dur) 1)) 60000]
      (chr "h") [(string/slice dur 0 (- (length dur) 1)) 3600000]
      (chr "d") [(string/slice dur 0 (- (length dur) 1)) 86400000]
      [dur 1000]))
  (def n (scan-number num-str))
  (if (and (number? n) (> n 0) (<= (* n mult-ms) max-duration-ms))
    (* n mult-ms)
    nil))

(defn valid-duration?
  "Validate non-zero nftables / systemd duration strings like `30m`, `1h`, `90s`, `2d`, or positive integer seconds."
  [dur]
  (not (nil? (duration-to-ms dur))))

(defn valid-snap-label?
  "Reject path separators, leading dashes/dots, dot-dot segments, and shell/whitespace metacharacters in snapshot labels."
  [lbl]
  (and (string? lbl)
       (not= lbl "")
       (nil? (string/find ".." lbl))
       (not (nil? (peg/match '(* (range "az" "AZ" "09")
                                 (any (+ (range "az" "AZ" "09") "." "_" "-"))
                                 -1)
                             lbl)))))

(defn- batch-unit-states
  "Query multiple systemd units in a single `systemctl is-active` subprocess."
  [cfg units]
  (def out @{})
  (when (= (length units) 0)
    (break out))
  (def argv (array/concat @[(bin-of cfg "systemctl" "systemctl") "is-active"] units))
  (def r (run-capture argv))
  (def lines (string/split "\n" (string/trimr (get r :stdout))))
  (for i 0 (length units)
    (def u (get units i))
    (def st (string/trim (or (get lines i) "")))
    (put out u (if (= st "") "unknown" st)))
  out)

(defn- unit-state
  [cfg unit]
  (get (batch-unit-states cfg @[unit]) unit "unknown"))

# =============================================================================
# 1. VM SHORTHAND / NAMESPACE RESOLVER & `ai-vm-ctl` FLEET LIFECYCLE
# =============================================================================

(defn- read-bounded-snapshot
  "Symlink-safe (`lstat`), size-bounded (`<= 256 KiB`) reader for VM-owned `/run/*/booted.jdn`."
  [path]
  (def st (file-stat path true))
  (when (and st (= (get st :type) :file) (<= (get st :size 0) 262144))
    (try
      (let [f (file/open path :r)]
        (when f
          (defer (file/close f)
            (file/read f 262145))))
      ([_] nil))))

(defn vm-pending-update?
  "Return true when a running VM's `/run/ai-vm-<id>/booted.jdn` differs from `/etc/kikko/vms/<id>.jdn`."
  [etc-kikko-dir run-dir vm-id]
  (def etc-jdn (string etc-kikko-dir "/vms/" vm-id ".jdn"))
  (def boot-jdn (string run-dir "/ai-vm-" vm-id "/booted.jdn"))
  (def etc-raw (if-let [rf (sys-fn :read-root-file)] (rf etc-jdn) (when (file-exists? etc-jdn) (slurp etc-jdn))))
  (def boot-raw (read-bounded-snapshot boot-jdn))
  (if (and etc-raw boot-raw (<= (length boot-raw) 262144))
    (not= etc-raw (string boot-raw))
    false))

(defn- app-vm-pending-update?
  [etc-kikko-dir run-dir app-key]
  (def etc-jdn (string etc-kikko-dir "/app-vms/" app-key ".jdn"))
  (def boot-jdn (string run-dir "/kikko-app-" app-key "/booted.jdn"))
  (def etc-raw (if-let [rf (sys-fn :read-root-file)] (rf etc-jdn) (when (file-exists? etc-jdn) (slurp etc-jdn))))
  (def boot-raw (read-bounded-snapshot boot-jdn))
  (if (and etc-raw boot-raw (<= (length boot-raw) 262144))
    (not= etc-raw (string boot-raw))
    false))

(defn- dotted-segment-prefix-match?
  "Match dotted shorthand like `s.b` against `sandbox.bravo` segment-by-segment."
  [query candidate]
  (def q-segs (string/split "." query))
  (def c-segs (string/split "." candidate))
  (if (< (length c-segs) (length q-segs))
    false
    (do
      (var ok true)
      (for i 0 (length q-segs)
        (when (not (string/has-prefix? (get q-segs i) (get c-segs i)))
          (set ok false)
          (break)))
      ok)))

(defn resolve-vm-id-pure
  "Pure, unit-testable VM identifier resolver supporting exact names, `--nth`,
   dotted namespaces (`sandbox`), `.leaf` / `leaf`, full prefixes, and segment prefixes (`s.b`)."
  [vm-ids default-vm-id active-set raw nth tty? pick-fn]
  (def q (or raw ""))
  (def nth-s (or nth ""))

  # 0. `--nth <1..N>` positional lookup
  (when (not= nth-s "")
    (def parsed
      (if (peg/match '(* (some (range "09")) -1) nth-s)
        (scan-number nth-s)
        nil))
    (if (or (nil? parsed) (< parsed 1) (> parsed (length vm-ids)))
      (break [:err (string "Error: No VM at position #" nth-s
                           " (" (length vm-ids) " configured: "
                           (string/join vm-ids " ") ").")]))
    (break [:ok (get vm-ids (- parsed 1))]))

  # 1. Empty query: single-VM shortcut, single-active-VM shortcut, TTY fzf picker, or defaultVmId
  (when (= q "")
    (when (= (length vm-ids) 1)
      (break [:ok (first vm-ids)]))
    (def active-ids (filter |(truthy? (get active-set $)) vm-ids))
    (when (= (length active-ids) 1)
      (break [:ok (first active-ids)]))
    (when (and tty? pick-fn)
      (def picked (pick-fn "SELECT VM // " vm-ids))
      (if (or (nil? picked) (= picked ""))
        (break [:err ""])
        (break [:ok picked])))
    (break [:ok default-vm-id]))

  # 2. Exact match (`win`, `sandbox.alpha`)
  (when (find |(= $ q) vm-ids)
    (break [:ok q]))

  # 3. Dotted namespace base key (`sandbox` -> `sandbox.*`)
  (def ns-prefix (string q "."))
  (def ns-matches (filter |(string/has-prefix? ns-prefix $) vm-ids))
  (when (= (length ns-matches) 1)
    (break [:ok (first ns-matches)]))
  (when (> (length ns-matches) 1)
    (def ns-active (filter |(truthy? (get active-set $)) ns-matches))
    (when (= (length ns-active) 1)
      (break [:ok (first ns-active)]))
    (when (and tty? pick-fn)
      (def picked (pick-fn (string "SELECT " q ".* // ") ns-matches))
      (if (or (nil? picked) (= picked ""))
        (break [:err ""])
        (break [:ok picked])))
    (break [:ok (first ns-matches)]))

  # 4. Unambiguous exact leaf name or `.leaf` (`bravo` or `.bravo` -> `sandbox.bravo`)
  (def leaf (if (string/has-prefix? "." q) (string/slice q 1) q))
  (when (not= leaf "")
    (def leaf-sfx (string "." leaf))
    (def exact-leaf (filter |(string/has-suffix? leaf-sfx $) vm-ids))
    (when (= (length exact-leaf) 1)
      (break [:ok (first exact-leaf)])))

  # 5. Unambiguous full-name prefix (`w` -> `win`, `sandbox.b` -> `sandbox.bravo`)
  (def pref-matches (filter |(string/has-prefix? q $) vm-ids))
  (when (= (length pref-matches) 1)
    (break [:ok (first pref-matches)]))

  # 6. Unambiguous dotted-segment prefix (`s.b` -> `sandbox.bravo`) or leaf-prefix (`br` / `.b`)
  (if (and (string/find "." q) (not (string/has-prefix? "." q)))
    (do
      (def dot-matches (filter |(dotted-segment-prefix-match? q $) vm-ids))
      (when (= (length dot-matches) 1)
        (break [:ok (first dot-matches)]))
      (when (> (length dot-matches) 1)
        (break [:err (string "Error: Ambiguous VM '" q "' matches: " (string/join dot-matches " "))])))
    (when (not= leaf "")
      (def needle (string "." leaf))
      (def leaf-pref (filter |(truthy? (string/find needle $)) vm-ids))
      (when (= (length leaf-pref) 1)
        (break [:ok (first leaf-pref)]))))

  (when (> (length pref-matches) 1)
    (break [:err (string "Error: Ambiguous VM prefix '" q "' matches: " (string/join pref-matches " "))]))

  [:err (string "Error: Unknown VM '" q "'. Configured VMs: " (string/join vm-ids " "))])

(defn- query-active-vm-set
  [cfg vm-ids]
  (def units (map |(string "ai-vm@" $ ".service") vm-ids))
  (def states (batch-unit-states cfg units))
  (def active @{})
  (each id vm-ids
    (when (= (get states (string "ai-vm@" id ".service")) "active")
      (put active id true)))
  active)

(defn- fzf-pick-vm
  [cfg active-set prompt-str candidates]
  (def lines
    (map (fn [id]
           (def st (if (get active-set id) "ACTIVE" "inactive"))
           (string/format "%s\t%-18s %s" id id st))
         candidates))
  (def proc
    (try
      (os/spawn [(bin-of cfg "fzf" "fzf")
                 "--delimiter=\t"
                 "--with-nth=2"
                 (string "--prompt=" prompt-str)
                 "--height=40%"
                 "--reverse"
                 "--color=bw"]
                :p {:in :pipe :out :pipe})
      ([_] nil)))
  (when (nil? proc)
    (break nil))
  (:write (get proc :in) (string (string/join lines "\n") "\n"))
  (:close (get proc :in))
  (def out (string/trim (or (:read (get proc :out) :all) "")))
  (:close (get proc :out))
  (def code (os/proc-wait proc))
  (if (or (not= code 0) (= out ""))
    nil
    (first (string/split "\t" out))))

(defn- resolve-vm-or-exit
  [cfg &opt raw nth]
  (def vm-ids (get cfg :vm-ids))
  (def active-set (query-active-vm-set cfg vm-ids))
  # Check stdin + stderr so interactive fzf works even inside `ID="$(kikko-ctl resolve-vm ...)"`!
  (def tty? (and (os/isatty stdin) (os/isatty stderr)))
  (def [tag val]
    (resolve-vm-id-pure
      vm-ids
      (get cfg :default-vm-id)
      active-set
      raw
      nth
      tty?
      (fn [prompt-str cands] (fzf-pick-vm cfg active-set prompt-str cands))))
  (when (= tag :err)
    (when (not= val "")
      (eprint val))
    (os/exit 1))
  val)

(defn- handle-resolve-vm
  [cfg args]
  (def raw (or (get args 0) ""))
  (def nth (or (get args 1) ""))
  (print (resolve-vm-or-exit cfg raw nth)))

(defn- handle-ai-vm-ctl
  [cfg args]
  (def vm-ids (get cfg :vm-ids))
  (def action (or (get args 0) "list"))
  (def raw-id (or (get args 1) ""))
  (def etc-dir (get cfg :etc-kikko-dir))
  (def run-dir (get cfg :run-dir))
  (def systemctl-bin (bin-of cfg "systemctl" "systemctl"))

  (case action
    "list"
    (do
      (printf "%-18s %-10s %-16s %-18s %s" "VM" "STATE" "ROLE" "PROFILE_KEY" "DESCRIPTION")
      (printf "%-18s %-10s %-16s %-18s %s" "--" "-----" "----" "-----------" "-----------")
      (def active-set (query-active-vm-set cfg vm-ids))
      (var has-pending false)
      (each meta (get cfg :vms)
        (def id (get meta :id))
        (def state
          (if (get active-set id)
            (if (vm-pending-update? etc-dir run-dir id)
              (do (set has-pending true) "ACTIVE*")
              "ACTIVE")
            "inactive"))
        (printf "%-18s %-10s %-16s %-18s %s"
                id state (get meta :role) (get meta :profile-key) (get meta :desc)))
      (when has-pending
        (print "")
        (print "  * ACTIVE* = running older generation; run 'ai-vm-ctl restart <vm>' or 'ai-vm-ctl restart-updated' when ready.")))

    "restart-updated"
    (do
      (def active-set (query-active-vm-set cfg vm-ids))
      (def updated-units @[])
      (each id vm-ids
        (when (and (get active-set id) (vm-pending-update? etc-dir run-dir id))
          (array/push updated-units (string "ai-vm@" id ".service"))))
      (if (= (length updated-units) 0)
        (print "All active Sandbox VMs are already running their latest configuration.")
        (if (not (root?))
          (reexec-as-root cfg "ai-vm-ctl" @["restart-updated"])
          (do
            (print "Restarting updated Sandbox VMs: " (string/join updated-units " "))
            (os/exit (run-interactive (array/concat @[systemctl-bin "restart"] updated-units)))))))

    "reload-updated"
    (handle-ai-vm-ctl cfg @["restart-updated"])

    "status"
    (do
      (when (and (= raw-id "") (> (length vm-ids) 1) (not (os/isatty stdin)))
        (eprint "Error: Specify a VM name (" (get cfg :vm-range-label)
                "; e.g., 'ai-vm-ctl status " (get cfg :default-vm-id) "')")
        (os/exit 1))
      (def id (resolve-vm-or-exit cfg raw-id))
      (os/exit (run-interactive [systemctl-bin "status" (string "ai-vm@" id ".service")])))

    "logs"
    (do
      (def id (resolve-vm-or-exit cfg raw-id))
      (os/exit (run-interactive [(bin-of cfg "journalctl" "journalctl") "-u" (string "ai-vm@" id ".service") "-f"])))

    "start"   (if (= raw-id "all")
                (if (not (root?))
                  (reexec-as-root cfg "ai-vm-ctl" @["start" "all"])
                  (os/exit (run-interactive (array/concat @[systemctl-bin "start"] (map |(string "ai-vm@" $ ".service") vm-ids)))))
                (do
                  (when (and (= raw-id "") (> (length vm-ids) 1) (not (os/isatty stdin)))
                    (eprint "Error: Specify a VM name (" (get cfg :vm-range-label)
                            "; e.g., 'ai-vm-ctl start " (get cfg :default-vm-id) "')")
                    (os/exit 1))
                  (def id (resolve-vm-or-exit cfg raw-id))
                  (if (not (root?))
                    (reexec-as-root cfg "ai-vm-ctl" @["start" id])
                    (os/exit (run-interactive [systemctl-bin "start" (string "ai-vm@" id ".service")])))))

    "stop"    (if (= raw-id "all")
                (if (not (root?))
                  (reexec-as-root cfg "ai-vm-ctl" @["stop" "all"])
                  (os/exit (run-interactive (array/concat @[systemctl-bin "stop"] (map |(string "ai-vm@" $ ".service") vm-ids)))))
                (do
                  (when (and (= raw-id "") (> (length vm-ids) 1) (not (os/isatty stdin)))
                    (eprint "Error: Specify a VM name (" (get cfg :vm-range-label)
                            "; e.g., 'ai-vm-ctl stop " (get cfg :default-vm-id) "')")
                    (os/exit 1))
                  (def id (resolve-vm-or-exit cfg raw-id))
                  (if (not (root?))
                    (reexec-as-root cfg "ai-vm-ctl" @["stop" id])
                    (os/exit (run-interactive [systemctl-bin "stop" (string "ai-vm@" id ".service")])))))

    "restart" (if (= raw-id "all")
                (if (not (root?))
                  (reexec-as-root cfg "ai-vm-ctl" @["restart" "all"])
                  (os/exit (run-interactive (array/concat @[systemctl-bin "restart"] (map |(string "ai-vm@" $ ".service") vm-ids)))))
                (do
                  (when (and (= raw-id "") (> (length vm-ids) 1) (not (os/isatty stdin)))
                    (eprint "Error: Specify a VM name (" (get cfg :vm-range-label)
                            "; e.g., 'ai-vm-ctl restart " (get cfg :default-vm-id) "')")
                    (os/exit 1))
                  (def id (resolve-vm-or-exit cfg raw-id))
                  (if (not (root?))
                    (reexec-as-root cfg "ai-vm-ctl" @["restart" id])
                    (os/exit (run-interactive [systemctl-bin "restart" (string "ai-vm@" id ".service")])))))

    "checkpoint"
    (do
      (when (and (= raw-id "") (> (length vm-ids) 1) (not (os/isatty stdin)))
        (eprint "Error: Specify a VM name (e.g., 'ai-vm-ctl checkpoint " (get cfg :default-vm-id) " activated')")
        (os/exit 1))
      (def id (resolve-vm-or-exit cfg raw-id))
      (def snap-label (or (get args 2) "activated"))
      (when (not (valid-snap-label? snap-label))
        (eprint "ai-vm-ctl: invalid checkpoint label '" snap-label "' (start with [A-Za-z0-9] and use [A-Za-z0-9._-]+ without '..' or '/')")
        (os/exit 2))
      (if (not (root?))
        (reexec-as-root cfg "ai-vm-ctl" @["checkpoint" id snap-label])
        (do
          (def base-dir (get cfg :vm-base-state-dir "/var/lib/ai-vms"))
          (def run-root (get cfg :run-dir "/run"))
          (def ckpt-root (string base-dir "/.checkpoints"))
          (def src-subvol (string base-dir "/" id))
          (def ckpt-leaf (string id "--" snap-label))
          (def dst-subvol (string ckpt-root "/" ckpt-leaf))
          (def qmp-sock (string run-root "/ai-vm-" id "/qmp.sock"))
          (def unit (string "ai-vm@" id ".service"))
          (def src-st (file-stat src-subvol true))
          (when (or (nil? src-st) (not= (get src-st :type) :directory))
            (eprint "ai-vm-ctl: VM state subvolume not found (or is a symlink): " src-subvol)
            (os/exit 1))
          (when-let [cst (file-stat ckpt-root true)]
            (when (or (not= (get cst :type) :directory) (not= (get cst :uid) 0))
              (eprint "ai-vm-ctl: refusing untrusted checkpoint directory: " ckpt-root)
              (os/exit 1)))
          (def iso? (truthy? (get cfg :isolate-vm-uids false)))
          (def ckpt-mode-str (if iso? "0700" "0750"))
          (def ckpt-grp (if iso? "root" "kvm"))
          (def ckpt-mode-oct (if iso? 8r700 8r750))
          (if (nil? (file-stat ckpt-root true))
            (do
              (def mk (run-capture [(bin-of cfg "install" "install") "-d" "-m" ckpt-mode-str "-o" "root" "-g" ckpt-grp ckpt-root]))
              (when (not= (get mk :exit-code) 0)
                (eprint "ai-vm-ctl: failed to create " ckpt-root ":\n" (get mk :stderr))
                (os/exit 1)))
            (when iso?
              # Tighten pre-existing 0750 root:kvm .checkpoints dir when isolateVmUids is enabled
              (run-capture [(bin-of cfg "install" "install") "-d" "-m" "0700" "-o" "root" "-g" "root" ckpt-root])))
          (when (not (nil? (file-stat dst-subvol true)))
            (eprint "ai-vm-ctl: checkpoint already exists at " dst-subvol " (pick a new label)")
            (os/exit 1))
          (def st-now (unit-state cfg unit))
          (def backend (ckpt-backend-of cfg))
          (cond
            (= st-now "active")
            (do
              (var sock-ready? (= (get (or (file-stat qmp-sock true) {}) :type) :socket))
              (var tries 0)
              (while (and (not sock-ready?) (< tries 40))
                (ev/sleep 0.05)
                (++ tries)
                (set sock-ready? (= (get (or (file-stat qmp-sock true) {}) :type) :socket)))
              (when (not sock-ready?)
                (eprint "ai-vm-ctl: " unit " is active, but QMP control socket is unavailable at " qmp-sock
                        " (restart the VM once to enable live QMP checkpoints)")
                (os/exit 1))
              (def res (qmp-live-bch-snapshot! qmp-sock ckpt-root ckpt-leaf src-subvol
                                               {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend}))
              (if (get res :ok)
                (print (string/format "[KIKKO VM CHECKPOINT] Created live CoW checkpoint (%s, QMP pause %.2f ms): %s"
                                      backend (get res :pause-ms 0) dst-subvol))
                (do
                  (eprint "ai-vm-ctl: live checkpoint failed"
                          (if (get res :resumed) " (VM resumed cleanly): " " (WARNING: check VM status): ")
                          (get res :error))
                  (os/exit 1))))

            (or (= st-now "inactive") (= st-now "failed"))
            (do
              (def res (bch-subvol-snapshot! src-subvol dst-subvol
                                             {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend}))
              (if (get res :ok)
                (print (string "[KIKKO VM CHECKPOINT] Created cold checkpoint (" backend "): " dst-subvol))
                (do
                  (eprint "ai-vm-ctl: checkpoint snapshot failed: " (get res :error))
                  (os/exit 1))))

            (do
              (eprint "ai-vm-ctl: " unit " is currently '" st-now "'; wait for transition to settle before checkpointing")
              (os/exit 1))))))

    "rollback"
    (do
      (def snap-label (or (get args 2) ""))
      (when (or (= raw-id "") (not (valid-snap-label? snap-label)))
        (eprint "Usage: ai-vm-ctl rollback <vm> <label>")
        (os/exit 2))
      (def id (resolve-vm-or-exit cfg raw-id))
      (if (not (root?))
        (reexec-as-root cfg "ai-vm-ctl" @["rollback" id snap-label])
        (do
          (def base-dir (get cfg :vm-base-state-dir "/var/lib/ai-vms"))
          (def ckpt-root (string base-dir "/.checkpoints"))
          (def ckpt-leaf (string id "--" snap-label))
          (def ckpt-path (string ckpt-root "/" ckpt-leaf))
          (def unit (string "ai-vm@" id ".service"))
          (def st-now (unit-state cfg unit))
          (when (not (rollback-state-allowed? st-now))
            (eprint "ai-vm-ctl: " unit " is currently '" st-now
                    "'; stop the VM first ('ai-vm-ctl stop " id "') before rolling back")
            (os/exit 1))
          (def cst (file-stat ckpt-path true))
          (when (or (nil? cst) (not= (get cst :type) :directory))
            (eprint "ai-vm-ctl: checkpoint not found (or is a symlink): " ckpt-path)
            (os/exit 1))
          (def iso? (truthy? (get cfg :isolate-vm-uids false)))
          (def fallback-mode (if iso? 8r700 8r750))
          (def backend (ckpt-backend-of cfg))
          (def res (bch-subvol-rollback! base-dir ckpt-root id ckpt-leaf
                                         {:mode fallback-mode :require-root-parent true :backend backend}))
          (if (get res :ok)
            (do
              (print (string "[KIKKO VM ROLLBACK] Restored VM '" id "' from checkpoint (" backend "): " ckpt-path))
              (when-let [w (get res :warning)]
                (eprint "ai-vm-ctl: warning: " w)))
            (do
              (eprint "ai-vm-ctl: failed to roll back VM '" id "' from " ckpt-path ": " (get res :error))
              (os/exit 1))))))

    "checkpoint-rm"
    (do
      (def id (resolve-vm-or-exit cfg raw-id))
      (def snap-label (or (get args 2) ""))
      (when (not (valid-snap-label? snap-label))
        (eprint "Usage: ai-vm-ctl checkpoint-rm <vm> <label>")
        (os/exit 2))
      (if (not (root?))
        (reexec-as-root cfg "ai-vm-ctl" @["checkpoint-rm" id snap-label])
        (do
          (def ckpt-path (string (get cfg :vm-base-state-dir "/var/lib/ai-vms") "/.checkpoints/" id "--" snap-label))
          (def res (bch-subvol-destroy! ckpt-path {:require-root-parent true :backend (ckpt-backend-of cfg)}))
          (if (get res :ok)
            (print "[KIKKO VM CHECKPOINT] Destroyed checkpoint: " ckpt-path)
            (do
              (eprint "ai-vm-ctl: failed to destroy checkpoint " ckpt-path ": " (get res :error))
              (os/exit 1))))))

    "checkpoints"
    (if (and (get cfg :isolate-vm-uids false) (not (root?)))
      (reexec-as-root cfg "ai-vm-ctl" (if (= raw-id "") @["checkpoints"] @["checkpoints" raw-id]))
      (do
        (def base-dir (get cfg :vm-base-state-dir "/var/lib/ai-vms"))
        (def ckpt-root (string base-dir "/.checkpoints"))
        (def filter-id (if (= raw-id "") "" (resolve-vm-or-exit cfg raw-id)))
        (def known-vm-ids @{})
        (each vid (get cfg :vm-ids [])
          (put known-vm-ids vid true))
        (if (not (dir-exists? ckpt-root))
          (print "No VM subvolume checkpoints found in " ckpt-root ".")
          (let [entries (try (os/dir ckpt-root) ([_] nil))]
            (if (nil? entries)
              (if (not (root?))
                (reexec-as-root cfg "ai-vm-ctl" (if (= raw-id "") @["checkpoints"] @["checkpoints" raw-id]))
                (do
                  (eprint "ai-vm-ctl: unable to read " ckpt-root)
                  (os/exit 1)))
              (do
                (def snaps
                  (filter (fn [e]
                            (def sep (string/find "--" e))
                            (def prefix (if sep (string/slice e 0 sep) ""))
                            (if (= filter-id "")
                              (truthy? (get known-vm-ids prefix))
                              (= prefix filter-id)))
                          (sort entries)))
                (if (= (length snaps) 0)
                  (print "No VM subvolume checkpoints found in " ckpt-root ".")
                  (each s snaps (print "  " ckpt-root "/" s)))))))))

    (do
      (print "Usage: ai-vm-ctl {start|stop|restart|status|logs|checkpoint|rollback|checkpoint-rm} [" (get cfg :vm-range-label)
             "] [label] | ai-vm-ctl {list|checkpoints|restart-updated}")
      (os/exit (if (or (= action "-h") (= action "--help") (= action "help")) 0 2)))))

# =============================================================================
# 2. TWO-UNIT SSH (`sshd.service`) vs. STRICT SFTP (`sshd-sftp.service`) AIRLOCK
# =============================================================================

(defn- airlock-unit-for-mode
  [target-mode]
  (if (= target-mode "sftp") "sshd-sftp.service" "sshd.service"))

(defn- airlock-conf-for-mode
  [target-mode]
  (if (= target-mode "sftp") "/etc/ssh/sshd_config_sftp" "/etc/ssh/sshd_config"))

(defn- active-airlock-mode
  "Inspect `sshd.service` and `sshd-sftp.service` directly via systemd (zero state files)."
  [cfg]
  (def states (batch-unit-states cfg @["sshd.service" "sshd-sftp.service"]))
  (cond
    (= (get states "sshd-sftp.service") "active") "sftp"
    (= (get states "sshd.service") "active")      "ssh"
    nil))

(defn format-seconds-human
  "Format integer seconds into compact `XhYmZs` strings."
  [secs-raw]
  (def total (max 0 (math/floor (or secs-raw 0))))
  (def h (math/floor (/ total 3600)))
  (def rem1 (% total 3600))
  (def m (math/floor (/ rem1 60)))
  (def s (% rem1 60))
  (def buf @"")
  (when (> h 0) (buffer/push-string buf (string h "h")))
  (when (> m 0) (buffer/push-string buf (string m "m")))
  (when (or (> s 0) (= (length buf) 0))
    (buffer/push-string buf (string s "s")))
  (string buf))

(defn format-nft-set-status
  "Format a `:nft-set-status` kernel Netlink struct `{:ok :open :expires-ms :error}` for display."
  [raw-st port-num]
  (def port-str (string port-num))
  (when (not (and (or (table? raw-st) (struct? raw-st)) (get raw-st :ok)))
    (break {:open false :expires-ms nil :detail "closed (nftables set unavailable)"}))

  (def open? (truthy? (get raw-st :open)))
  (def exp-ms (get raw-st :expires-ms))
  (def exp-sec (when (and (number? exp-ms) (> exp-ms 0)) (math/ceil (/ exp-ms 1000))))
  {:open open?
   :expires-ms (when (and (number? exp-ms) (> exp-ms 0)) exp-ms)
   :detail (if open?
             (if exp-sec
               (string "open (port " port-str ", expires " (format-seconds-human exp-sec) ")")
               (string "open (port " port-str ")"))
             "closed (empty @ssh_allowed_ports)")})

# -----------------------------------------------------------------------------
# Pure Memory-Safe Janet `NETLINK_NETFILTER` `nf_tables` Set Codec
# -----------------------------------------------------------------------------
# Linux UAPI constants (`<linux/netlink.h>`, `<linux/netfilter/{nfnetlink,nf_tables}.h>`):
(def- nlmsg-noop                 1)
(def- nlmsg-error                2)
(def- nlmsg-done                 3)
(def- nlm-f-request              0x0001)
(def- nlm-f-ack                  0x0004)
(def- nlm-f-dump                 0x0300) # NLM_F_ROOT | NLM_F_MATCH
(def- nlm-f-create               0x0400)
(def- nla-f-nested               0x8000)
(def- nla-f-net-byteorder        0x4000)
(def- nla-type-mask              0x3FFF)
(def- af-unspec                  0)
(def- nfproto-inet               1)
(def- nfproto-ipv4               2)
(var- active-nft-family          nfproto-inet)
(def- nfnl-subsys-nftables       10)
(def- nfnl-msg-batch-begin       16)
(def- nfnl-msg-batch-end         17)
(def- nft-msg-newsetelem         0x0a0c) # (NFNL_SUBSYS_NFTABLES << 8) | 12
(def- nft-msg-getsetelem         0x0a0d) # (NFNL_SUBSYS_NFTABLES << 8) | 13
(def- nft-msg-delsetelem         0x0a0e) # (NFNL_SUBSYS_NFTABLES << 8) | 14
(def- nft-msg-destroysetelem     0x0a1e) # (NFNL_SUBSYS_NFTABLES << 8) | 30 (Linux 6.3+ idempotent delete)
(def- nfta-list-elem             1)
(def- nfta-set-elem-list-table   1)
(def- nfta-set-elem-list-set     2)
(def- nfta-set-elem-list-elems   3)
(def- nfta-set-elem-key          1)
(def- nfta-set-elem-flags        3)
(def- nfta-set-elem-timeout      4)
(def- nfta-set-elem-expiration   5)
(def- nft-set-elem-interval-end  1)
(def- nfta-data-value            1)
(def- nft-max-ident-len          256)

(def- host-le?
  (if-let [f (sys-fn :little-endian?)]
    (f)
    true))

(defn- errno-message
  [pos-err]
  (if (and (number? pos-err) (>= pos-err 1) (<= pos-err 4095))
    (if-let [f (sys-fn :errno-string)]
      (f pos-err)
      (string "errno " pos-err))
    (string "errno " pos-err)))

(defn- nla-align
  [n]
  (- (+ n 3) (% (+ n 3) 4)))

(defn- push-u16-he
  [buf val]
  (def v (math/floor val))
  (def b0 (% v 256))
  (def b1 (% (math/floor (/ v 256)) 256))
  (if host-le?
    (buffer/push-byte buf b0 b1)
    (buffer/push-byte buf b1 b0))
  buf)

(defn- push-u32-he
  [buf val]
  (var v (math/floor val))
  (def b0 (% v 256)) (set v (math/floor (/ v 256)))
  (def b1 (% v 256)) (set v (math/floor (/ v 256)))
  (def b2 (% v 256)) (set v (math/floor (/ v 256)))
  (def b3 (% v 256))
  (if host-le?
    (buffer/push-byte buf b0 b1 b2 b3)
    (buffer/push-byte buf b3 b2 b1 b0))
  buf)

(defn- push-u16-be
  [buf val]
  (def v (math/floor val))
  (buffer/push-byte buf (% (math/floor (/ v 256)) 256) (% v 256))
  buf)

(defn- push-u64-be
  [buf val]
  (var rem (math/floor val))
  (def tmp (array/new-filled 8 0))
  (loop [i :down-to [7 0]]
    (put tmp i (% rem 256))
    (set rem (math/floor (/ rem 256))))
  (each b tmp (buffer/push-byte buf b))
  buf)

(defn- read-u16-he
  [bytes off]
  (def b0 (get bytes off))
  (def b1 (get bytes (+ off 1)))
  (if host-le?
    (+ b0 (* b1 256))
    (+ b1 (* b0 256))))

(defn- read-u32-he
  [bytes off]
  (def b0 (get bytes off))
  (def b1 (get bytes (+ off 1)))
  (def b2 (get bytes (+ off 2)))
  (def b3 (get bytes (+ off 3)))
  (if host-le?
    (+ b0 (* b1 256) (* b2 65536) (* b3 16777216))
    (+ b3 (* b2 256) (* b1 65536) (* b0 16777216))))

(defn- read-i32-he
  [bytes off]
  (def u (read-u32-he bytes off))
  (if (>= u 2147483648) (- u 4294967296) u))

(defn- read-u16-be
  [bytes off]
  (+ (* (get bytes off) 256) (get bytes (+ off 1))))

(defn- read-u64-be
  [bytes off]
  (var acc 0)
  (for i 0 8
    (set acc (+ (* acc 256) (get bytes (+ off i)))))
  acc)

(defn- push-nlattr
  [buf attr-type payload]
  (def plen (length payload))
  (def nla-len (+ 4 plen))
  (def pad (- (nla-align nla-len) nla-len))
  (push-u16-he buf nla-len)
  (push-u16-he buf attr-type)
  (buffer/push-string buf payload)
  (repeat pad (buffer/push-byte buf 0))
  buf)

(defn- push-nlattr-strz
  [buf attr-type s]
  (push-nlattr buf attr-type (string s "\0")))

(defn- push-nlattr-nested
  [buf attr-type inner]
  (push-nlattr buf (+ nla-f-nested attr-type) inner))

(defn- push-nfgen-nlmsg
  [buf msg-type flags msg-seq family res-id-be payload]
  (def plen (length payload))
  (def msg-len (+ 20 (nla-align plen)))
  (def pad (- (nla-align plen) plen))
  (push-u32-he buf msg-len)
  (push-u16-he buf msg-type)
  (push-u16-he buf flags)
  (push-u32-he buf msg-seq)
  (push-u32-he buf 0) # nlmsg_pid = 0 (kernel fills on reply)
  (buffer/push-byte buf family 0) # nfgen_family, NFNETLINK_V0
  (push-u16-be buf res-id-be)
  (buffer/push-string buf payload)
  (repeat pad (buffer/push-byte buf 0))
  buf)

(defn valid-nft-ident?
  [s]
  (and (string? s)
       (> (length s) 0)
       (< (length s) nft-max-ident-len)
       (nil? (string/find "\0" s))))

(defn- valid-port-num?
  [p]
  (and (number? p) (= p (math/floor p)) (>= p 1) (<= p 65535)))

(defn- valid-ttl-ms?
  [ttl-ms]
  (or (nil? ttl-ms)
      (and (number? ttl-ms)
           (= ttl-ms (math/floor ttl-ms))
           (>= ttl-ms 1)
           (<= ttl-ms max-duration-ms))))

(defn nft-encode-getsetelem
  "Encode a single `NFT_MSG_GETSETELEM` (`NLM_F_REQUEST | NLM_F_DUMP`) Netlink datagram."
  [table-name set-name msg-seq &opt family]
  (default family active-nft-family)
  (when (or (not (valid-nft-ident? table-name))
            (not (valid-nft-ident? set-name))
            (not (and (number? msg-seq) (= msg-seq (math/floor msg-seq))
                      (>= msg-seq 0) (<= msg-seq 4294967295))))
    (break nil))
  (def body @"")
  (push-nlattr-strz body nfta-set-elem-list-table table-name)
  (push-nlattr-strz body nfta-set-elem-list-set set-name)
  (def out @"")
  (push-nfgen-nlmsg out nft-msg-getsetelem (+ nlm-f-request nlm-f-dump)
                    msg-seq family 0 body)
  (string out))

(defn nft-encode-set-batch
  "Encode an atomic `NFNL_MSG_BATCH` (`DELSETELEM` set flush and/or `NEWSETELEM` port + optional `ttl-ms`)."
  [table-name set-name do-flush? do-add? port ttl-ms &opt family]
  (default family active-nft-family)
  (when (not (and (valid-nft-ident? table-name) (valid-nft-ident? set-name)))
    (break nil))
  (when (and (not do-flush?) (not do-add?))
    (break nil))
  (when (and do-add? (or (not (valid-port-num? port)) (not (valid-ttl-ms? ttl-ms))))
    (break nil))

  (def out @"")
  (var msg-seq 1)
  (push-nfgen-nlmsg out nfnl-msg-batch-begin nlm-f-request msg-seq
                    af-unspec nfnl-subsys-nftables "")
  (++ msg-seq)

  (when do-flush?
    (def fbody @"")
    (push-nlattr-strz fbody nfta-set-elem-list-table table-name)
    (push-nlattr-strz fbody nfta-set-elem-list-set set-name)
    (def fflags (if do-add? nlm-f-request (+ nlm-f-request nlm-f-ack)))
    (push-nfgen-nlmsg out nft-msg-delsetelem fflags msg-seq family 0 fbody)
    (++ msg-seq))

  (when do-add?
    (def key-val @"")
    (push-u16-be key-val port)
    (def key-nested @"")
    (push-nlattr key-nested nfta-data-value key-val)

    (def elem @"")
    (push-nlattr-nested elem nfta-set-elem-key key-nested)
    (when ttl-ms
      (def ttl-val @"")
      (push-u64-be ttl-val ttl-ms)
      (push-nlattr elem nfta-set-elem-timeout ttl-val))

    (def elems-list @"")
    (push-nlattr-nested elems-list nfta-list-elem elem)

    (def abody @"")
    (push-nlattr-strz abody nfta-set-elem-list-table table-name)
    (push-nlattr-strz abody nfta-set-elem-list-set set-name)
    (push-nlattr-nested abody nfta-set-elem-list-elems elems-list)

    (push-nfgen-nlmsg out nft-msg-newsetelem
                      (+ nlm-f-request nlm-f-create nlm-f-ack)
                      msg-seq family 0 abody)
    (++ msg-seq))

  (push-nfgen-nlmsg out nfnl-msg-batch-end nlm-f-request msg-seq
                    af-unspec nfnl-subsys-nftables "")
  (string out))

(defn parse-nlattrs
  "Bounds-checked Netlink TLV walker over `bytes[start..end]`, returning
   `[[attr-type payload-slice] ...]` or `:malformed`."
  [bytes start end]
  (when (or (not (bytes? bytes)) (< start 0) (> end (length bytes)) (> start end))
    (break :malformed))
  (def out @[])
  (var off start)
  (var ok true)
  (while (< off end)
    (def rem (- end off))
    (when (< rem 4)
      (set ok false)
      (break))
    (def nla-len (read-u16-he bytes off))
    (def raw-type (read-u16-he bytes (+ off 2)))
    (when (or (< nla-len 4) (> nla-len rem))
      (set ok false)
      (break))
    (array/push out [(band raw-type nla-type-mask)
                     (string/slice bytes (+ off 4) (+ off nla-len))])
    (def step (nla-align nla-len))
    (cond
      (<= step rem)    (set off (+ off step))
      (= nla-len rem)  (set off end)
      (do (set ok false) (break))))
  (if ok out :malformed))

(defn- parse-nlmsg-frames
  "Decode raw Netlink datagram frames into `[{:type :flags :seq :pid :body} ...]` or `[:err msg]`."
  [frames portid]
  (def msgs @[])
  (var fail-msg nil)
  (each frame frames
    (when fail-msg (break))
    (when (not (bytes? frame))
      (set fail-msg "non-byte Netlink frame")
      (break))
    (def flen (length frame))
    (var off 0)
    (while (< off flen)
      (def rem (- flen off))
      (when (< rem 16)
        (set fail-msg "truncated nlmsghdr")
        (break))
      (def nlmsg-len   (read-u32-he frame off))
      (def nlmsg-type  (read-u16-he frame (+ off 4)))
      (def nlmsg-flags (read-u16-he frame (+ off 6)))
      (def nlmsg-seq   (read-u32-he frame (+ off 8)))
      (def nlmsg-pid   (read-u32-he frame (+ off 12)))
      (when (or (< nlmsg-len 16) (> nlmsg-len rem))
        (set fail-msg "invalid nlmsg_len")
        (break))
      (when (and (> portid 0) (> nlmsg-pid 0) (not= nlmsg-pid portid))
        (set fail-msg "mismatched Netlink portid")
        (break))
      (array/push msgs {:type nlmsg-type
                        :flags nlmsg-flags
                        :seq nlmsg-seq
                        :pid nlmsg-pid
                        :body (string/slice frame (+ off 16) (+ off nlmsg-len))})
      (def step (nla-align nlmsg-len))
      (cond
        (<= step rem)     (set off (+ off step))
        (= nlmsg-len rem) (set off flen)
        (do (set fail-msg "unaligned trailing Netlink bytes") (break)))))
  (if fail-msg
    [:err fail-msg]
    [:ok msgs]))

(defn nft-decode-batch-reply
  "Validate kernel `NLMSG_ERROR` ACK/errno frames returned for an `NFNL_MSG_BATCH`."
  [frames portid]
  (def [tag res] (parse-nlmsg-frames frames portid))
  (when (= tag :err)
    (break {:ok false :error res}))
  (var saw-ack false)
  (var err-out nil)
  (each m res
    (when (= (get m :type) nlmsg-error)
      (def body (get m :body))
      (if (< (length body) 20)
        (do (set err-out {:ok false :error "truncated NLMSG_ERROR"}) (break))
        (let [code (read-i32-he body 0)]
          (if (= code 0)
            (set saw-ack true)
            (let [pos-err (math/abs code)]
              (set err-out {:ok false :errno pos-err :error (errno-message pos-err)})
              (break)))))))
  (cond
    err-out err-out
    saw-ack {:ok true}
    {:ok false :error "missing nf_tables Netlink ACK"}))

(defn- decode-single-set-elem
  "Extract `{:port u16 :interval-end? bool :timeout-ms (num|nil) :expires-ms (num|nil)}` from `NFTA_LIST_ELEM`."
  [elem-bytes]
  (def attrs (parse-nlattrs elem-bytes 0 (length elem-bytes)))
  (when (= attrs :malformed)
    (break :malformed))
  (var port nil)
  (var interval-end? false)
  (var timeout-ms nil)
  (var expires-ms nil)
  (var bad false)
  (each [atype aval] attrs
    (case atype
      nfta-set-elem-key
      (let [kattrs (parse-nlattrs aval 0 (length aval))]
        (if (= kattrs :malformed)
          (do (set bad true) (break))
          (each [ktype kval] kattrs
            (when (and (= ktype nfta-data-value) (= (length kval) 2))
              (set port (read-u16-be kval 0))))))

      nfta-set-elem-flags
      (if (= (length aval) 4)
        (when (not= (% (get aval 3) 2) 0)
          (set interval-end? true))
        (do (set bad true) (break)))

      nfta-set-elem-timeout
      (if (= (length aval) 8)
        (set timeout-ms (read-u64-be aval 0))
        (do (set bad true) (break)))

      nfta-set-elem-expiration
      (if (= (length aval) 8)
        (set expires-ms (read-u64-be aval 0))
        (do (set bad true) (break)))))
  (if bad
    :malformed
    {:port port :interval-end? interval-end? :timeout-ms timeout-ms :expires-ms expires-ms}))

(defn nft-decode-set-dump-all
  "Decode `NFT_MSG_GETSETELEM` (`NLM_F_DUMP`) kernel reply frames into `{:ok true :elems [{:port :expires-ms} ...]}`."
  [frames portid expect-seq]
  (def [tag msgs] (parse-nlmsg-frames frames portid))
  (when (= tag :err)
    (break {:ok false :elems [] :error msgs}))

  (var saw-done false)
  (def elems @[])
  (var err-out nil)

  (each m msgs
    (when err-out (break))
    (def mtype (get m :type))
    (def mseq  (get m :seq))
    (def body  (get m :body))
    (when (and expect-seq (not= mtype nlmsg-error) (not= mtype nlmsg-noop) (not= mseq expect-seq))
      (set err-out {:ok false :elems [] :error "mismatched Netlink dump sequence"})
      (break))
    (cond
      (= mtype nlmsg-noop)
      nil

      (= mtype nlmsg-error)
      (if (< (length body) 20)
        (set err-out {:ok false :elems [] :error "truncated NLMSG_ERROR"})
        (let [code (read-i32-he body 0)
              pos-err (math/abs code)]
          (set err-out {:ok false :elems [] :errno pos-err
                        :error (if (= code 0) "unexpected NLMSG_ERROR ACK in set dump" (errno-message pos-err))})))

      (= mtype nlmsg-done)
      (do
        (when (>= (length body) 4)
          (def dcode (read-i32-he body 0))
          (when (< dcode 0)
            (def pos-err (math/abs dcode))
            (set err-out {:ok false :elems [] :errno pos-err :error (errno-message pos-err)})))
        (set saw-done true))

      (or (= mtype nft-msg-newsetelem) (= mtype nft-msg-getsetelem))
      (if (< (length body) 4)
        (set err-out {:ok false :elems [] :error "truncated nfgenmsg in set dump"})
        (let [top-attrs (parse-nlattrs body 4 (length body))]
          (if (= top-attrs :malformed)
            (set err-out {:ok false :elems [] :error "malformed top-level nf_tables attributes"})
            (each [atype aval] top-attrs
              (when (and (nil? err-out) (= atype nfta-set-elem-list-elems))
                (def list-attrs (parse-nlattrs aval 0 (length aval)))
                (if (= list-attrs :malformed)
                  (set err-out {:ok false :elems [] :error "malformed NFTA_SET_ELEM_LIST_ELEMENTS"})
                  (each [etype eval-bytes] list-attrs
                    (when (and (nil? err-out) (= etype nfta-list-elem))
                      (def elem (decode-single-set-elem eval-bytes))
                      (if (= elem :malformed)
                        (set err-out {:ok false :elems [] :error "malformed NFTA_LIST_ELEM"})
                        (when (and (not (get elem :interval-end?)) (valid-port-num? (get elem :port)))
                          (array/push elems {:port (get elem :port)
                                             :timeout-ms (get elem :timeout-ms)
                                             :expires-ms (get elem :expires-ms)})))))))))))))

  (cond
    err-out err-out
    (not saw-done) {:ok false :elems [] :error "incomplete nf_tables Netlink dump"}
    {:ok true :elems (tuple ;elems)}))

(defn nft-decode-set-dump
  "Decode `NFT_MSG_GETSETELEM` (`NLM_F_DUMP`) kernel reply frames for `want-port`."
  [frames portid expect-seq want-port]
  (def all-res (nft-decode-set-dump-all frames portid expect-seq))
  (if (not (get all-res :ok))
    {:ok false
     :open false
     :errno (get all-res :errno)
     :error (get all-res :error)}
    (do
      (var found false)
      (var found-exp nil)
      (each el (get all-res :elems)
        (when (= (get el :port) want-port)
          (set found true)
          (set found-exp (get el :expires-ms))))
      {:ok true :open found :expires-ms found-exp})))

(defn nft-encode-elems-batch
  "Encode an atomic multi-set `NFNL_MSG_BATCH` over `ops` (`[{:set :op (:flush|:del|:add) :ports [...] :ttl-ms ...}]`)."
  [table-name ops]
  (when (or (not (valid-nft-ident? table-name))
            (not (indexed? ops))
            (= (length ops) 0))
    (break nil))

  (def out @"")
  (var msg-seq 1)
  (var emitted 0)
  (var bad false)
  (push-nfgen-nlmsg out nfnl-msg-batch-begin nlm-f-request msg-seq
                    af-unspec nfnl-subsys-nftables "")
  (++ msg-seq)

  (each spec ops
    (when bad (break))
    (def set-name (get spec :set))
    (def op       (get spec :op))
    (def ports    (or (get spec :ports) []))
    (def ttl-ms   (get spec :ttl-ms))
    (when (not (valid-nft-ident? set-name))
      (set bad true)
      (break))
    (case op
      :flush
      (do
        (def fbody @"")
        (push-nlattr-strz fbody nfta-set-elem-list-table table-name)
        (push-nlattr-strz fbody nfta-set-elem-list-set set-name)
        (push-nfgen-nlmsg out nft-msg-delsetelem (+ nlm-f-request nlm-f-ack) msg-seq active-nft-family 0 fbody)
        (++ msg-seq)
        (++ emitted))

      :del
      (when (> (length ports) 0)
        (when (not (all valid-port-num? ports))
          (set bad true)
          (break))
        (def elems-list @"")
        (each p ports
          (def kv @"")
          (push-u16-be kv p)
          (def kn @"")
          (push-nlattr kn nfta-data-value kv)
          (def el @"")
          (push-nlattr-nested el nfta-set-elem-key kn)
          (push-nlattr-nested elems-list nfta-list-elem el))
        (def dbody @"")
        (push-nlattr-strz dbody nfta-set-elem-list-table table-name)
        (push-nlattr-strz dbody nfta-set-elem-list-set set-name)
        (push-nlattr-nested dbody nfta-set-elem-list-elems elems-list)
        # Use `NFT_MSG_DESTROYSETELEM` (`0x0a1e`, Linux 6.3+) so deleting an already-absent
        # or just-expired element is idempotent instead of aborting the batch with `-ENOENT`.
        (push-nfgen-nlmsg out nft-msg-destroysetelem (+ nlm-f-request nlm-f-ack) msg-seq active-nft-family 0 dbody)
        (++ msg-seq)
        (++ emitted))

      :add
      (when (> (length ports) 0)
        (when (or (not (all valid-port-num? ports)) (not (valid-ttl-ms? ttl-ms)))
          (set bad true)
          (break))
        (def elems-list @"")
        (each p ports
          (def kv @"")
          (push-u16-be kv p)
          (def kn @"")
          (push-nlattr kn nfta-data-value kv)
          (def el @"")
          (push-nlattr-nested el nfta-set-elem-key kn)
          (when ttl-ms
            (def tv @"")
            (push-u64-be tv ttl-ms)
            (push-nlattr el nfta-set-elem-timeout tv))
          (push-nlattr-nested elems-list nfta-list-elem el))
        (def abody @"")
        (push-nlattr-strz abody nfta-set-elem-list-table table-name)
        (push-nlattr-strz abody nfta-set-elem-list-set set-name)
        (push-nlattr-nested abody nfta-set-elem-list-elems elems-list)
        (push-nfgen-nlmsg out nft-msg-newsetelem
                          (+ nlm-f-request nlm-f-create nlm-f-ack)
                          msg-seq active-nft-family 0 abody)
        (++ msg-seq)
        (++ emitted))

      (set bad true)))

  (if (or bad (= emitted 0))
    nil
    (do
      (push-nfgen-nlmsg out nfnl-msg-batch-end nlm-f-request msg-seq
                        af-unspec nfnl-subsys-nftables "")
      (string out))))

(defn- nft-netlink-status
  [port-num]
  (def req (nft-encode-getsetelem "filter" "ssh_allowed_ports" 1))
  (when (nil? req)
    (break {:ok false :open false :error "invalid nf_tables dump parameters"}))
  (def txrx (sys-fn :netlink-netfilter-txrx))
  (when (nil? txrx)
    (break {:ok false :open false :error "missing :kikko-cli-sys Netlink substrate"}))
  (def io-res (txrx req))
  (if (not (get io-res :ok))
    {:ok false :open false :error (get io-res :error)}
    (nft-decode-set-dump (get io-res :frames) (get io-res :portid 0) 1 port-num)))

(defn- nft-netlink-open!
  [port-num ttl-ms replace-flush?]
  (def batch (nft-encode-set-batch "filter" "ssh_allowed_ports"
                                   (truthy? replace-flush?) true port-num ttl-ms))
  (when (nil? batch)
    (break {:ok false :error "invalid nf_tables set open parameters"}))
  (def txrx (sys-fn :netlink-netfilter-txrx))
  (when (nil? txrx)
    (break {:ok false :error "missing :kikko-cli-sys Netlink substrate"}))
  (def io-res (txrx batch))
  (if (not (get io-res :ok))
    {:ok false :error (get io-res :error)}
    (nft-decode-batch-reply (get io-res :frames) (get io-res :portid 0))))

(defn- nft-netlink-flush!
  []
  (def batch (nft-encode-set-batch "filter" "ssh_allowed_ports" true false 0 nil))
  (when (nil? batch)
    (break {:ok false :error "invalid nf_tables set flush parameters"}))
  (def txrx (sys-fn :netlink-netfilter-txrx))
  (when (nil? txrx)
    (break {:ok false :error "missing :kikko-cli-sys Netlink substrate"}))
  (def io-res (txrx batch))
  (if (not (get io-res :ok))
    {:ok false :error (get io-res :error)}
    (nft-decode-batch-reply (get io-res :frames) (get io-res :portid 0))))

(defn- nft-ssh-set-status
  "Inspect `inet filter ssh_allowed_ports` directly over `NETLINK_NETFILTER` (when root) or via systemd."
  [cfg cur-mode]
  (def port (get cfg :ssh-port))
  (def port-num (get cfg :ssh-port-num))
  (if (root?)
    (format-nft-set-status (nft-netlink-status port-num) port-num)
    (if cur-mode
      (let [timer-active? (= (unit-state cfg "kikko-ssh-window-expiry.timer") "active")]
        {:open true
         :expires-ms nil
         :detail (if timer-active?
                   (string "open (port " port ", timed window active)")
                   (string "open (port " port ")"))})
      {:open false :expires-ms nil :detail "closed"})))

(defn- nft-netlink-dump-set
  [set-name]
  (def req (nft-encode-getsetelem "filter" set-name 1))
  (when (nil? req)
    (break {:ok false :elems [] :error "invalid nf_tables dump parameters"}))
  (def txrx (sys-fn :netlink-netfilter-txrx))
  (when (nil? txrx)
    (break {:ok false :elems [] :error "missing :kikko-cli-sys Netlink substrate"}))
  (def io-res (txrx req))
  (if (not (get io-res :ok))
    {:ok false :elems [] :error (get io-res :error)}
    (nft-decode-set-dump-all (get io-res :frames) (get io-res :portid 0) 1)))

(defn- nft-netlink-exec-ops!
  [ops]
  (when (= (length ops) 0)
    (break {:ok true}))
  (def batch (nft-encode-elems-batch "filter" ops))
  (when (nil? batch)
    (break {:ok false :error "invalid nf_tables multi-set batch parameters"}))
  (def txrx (sys-fn :netlink-netfilter-txrx))
  (when (nil? txrx)
    (break {:ok false :error "missing :kikko-cli-sys Netlink substrate"}))
  (def io-res (txrx batch))
  (if (not (get io-res :ok))
    {:ok false :error (get io-res :error)}
    (nft-decode-batch-reply (get io-res :frames) (get io-res :portid 0))))

(defn resolve-lan-spec
  "Resolve a named LAN app profile (`localsend`, `syncthing`) or explicit protocol/port spec
   (`tcp/<port>`, `udp/<port>`, `port/<port>`) into `{:label :tcp [...] :udp [...]}` or `nil`.
   Bare integers are intentionally NOT matched here so bare-second durations (`300`, `900`) never collide with port numbers."
  [raw]
  (when (or (not (string? raw)) (= raw ""))
    (break nil))
  (def s (string/ascii-lower (string/trim raw)))
  (cond
    (or (= s "localsend") (= s "app-localsend"))
    {:label "localsend" :tcp [53317] :udp [53317]}

    (or (= s "syncthing") (= s "app-syncthing"))
    {:label "syncthing" :tcp [22000] :udp [22000 21027]}

    (string/has-prefix? "tcp/" s)
    (let [ps (string/slice s 4)
          p  (when (peg/match '(* (some (range "09")) -1) ps) (scan-number ps))]
      (when (valid-port-num? p)
        {:label (string "tcp/" p) :tcp [p] :udp []}))

    (string/has-prefix? "udp/" s)
    (let [ps (string/slice s 4)
          p  (when (peg/match '(* (some (range "09")) -1) ps) (scan-number ps))]
      (when (valid-port-num? p)
        {:label (string "udp/" p) :tcp [] :udp [p]}))

    (string/has-prefix? "port/" s)
    (let [ps (string/slice s 5)
          p  (when (peg/match '(* (some (range "09")) -1) ps) (scan-number ps))]
      (when (valid-port-num? p)
        {:label (string "tcp+udp/" p) :tcp [p] :udp [p]}))

    nil))

(defn- present-ports-map
  [dump-res]
  (def m @{})
  (when (get dump-res :ok)
    (each el (get dump-res :elems)
      (put m (get el :port) true)))
  m)

(defn- lan-open-spec!
  [spec ttl-ms]
  (def tcp-ports (get spec :tcp))
  (def udp-ports (get spec :udp))
  (def ops @[])
  # `NFT_MSG_DESTROYSETELEM` is idempotent on missing elements and atomically clears any
  # pre-existing entry in the same `NFNL_MSG_BATCH` so `NFT_MSG_NEWSETELEM` refreshes TTL cleanly.
  (when (> (length tcp-ports) 0)
    (array/push ops {:set "app_tcp_allowed_ports" :op :del :ports tcp-ports})
    (array/push ops {:set "app_tcp_allowed_ports" :op :add :ports tcp-ports :ttl-ms ttl-ms}))
  (when (> (length udp-ports) 0)
    (array/push ops {:set "app_udp_allowed_ports" :op :del :ports udp-ports})
    (array/push ops {:set "app_udp_allowed_ports" :op :add :ports udp-ports :ttl-ms ttl-ms}))
  (nft-netlink-exec-ops! ops))

(defn- lan-close-spec!
  [spec]
  (def tcp-ports (get spec :tcp))
  (def udp-ports (get spec :udp))
  (def ops @[])
  (when (> (length tcp-ports) 0)
    (array/push ops {:set "app_tcp_allowed_ports" :op :del :ports tcp-ports}))
  (when (> (length udp-ports) 0)
    (array/push ops {:set "app_udp_allowed_ports" :op :del :ports udp-ports}))
  (nft-netlink-exec-ops! ops))

(defn- lan-flush-all!
  []
  (nft-netlink-exec-ops!
    @[{:set "app_tcp_allowed_ports" :op :flush}
      {:set "app_udp_allowed_ports" :op :flush}]))

(defn- lan-spec-open?
  [spec]
  (def tcp-d (nft-netlink-dump-set "app_tcp_allowed_ports"))
  (def udp-d (nft-netlink-dump-set "app_udp_allowed_ports"))
  (when (or (not (get tcp-d :ok)) (not (get udp-d :ok)))
    (break false))
  (def cur-tcp (present-ports-map tcp-d))
  (def cur-udp (present-ports-map udp-d))
  (and (all |(get cur-tcp $) (get spec :tcp))
       (all |(get cur-udp $) (get spec :udp))))

(defn- format-lan-elems
  [proto elems]
  (if (= (length elems) 0)
    "closed"
    (string/join
      (map (fn [el]
             (def p (get el :port))
             (def exp-ms (get el :expires-ms))
             (if (and (number? exp-ms) (> exp-ms 0))
               (string p "/" proto " (expires " (format-seconds-human (math/ceil (/ exp-ms 1000))) ")")
               (string p "/" proto)))
           (sort-by |(get $ :port) (array/slice elems)))
      ", ")))

(defn- print-lan-status
  [cfg]
  (if (root?)
    (do
      (def tcp-d (nft-netlink-dump-set "app_tcp_allowed_ports"))
      (def udp-d (nft-netlink-dump-set "app_udp_allowed_ports"))
      (print (string "LAN App TCP (@app_tcp)    : "
                     (if (get tcp-d :ok) (format-lan-elems "tcp" (get tcp-d :elems)) "unavailable")))
      (print (string "LAN App UDP (@app_udp)    : "
                     (if (get udp-d :ok) (format-lan-elems "udp" (get udp-d :elems)) "unavailable"))))
    (let [ls-active? (= (unit-state cfg "kikko-app-vm@app-localsend.service") "active")]
      (print (string "LAN App Airlock           : "
                     (if ls-active?
                       "53317/tcp+udp auto-open (app-localsend active); run 'sudo kikko-lan status' for exact TTLs"
                       "run 'sudo kikko-lan status' to inspect live @app_{tcp,udp}_allowed_ports"))))))

# -----------------------------------------------------------------------------
# Root-Owned Runtime Airlock TTL State (`/run/kikko/airlock-state.jdn`)
# -----------------------------------------------------------------------------
# Persists active SSH and LAN airlock monotonic deadlines across direct
# `systemctl reload nftables.service` reloads (whose `nft -f` flushes sets).
# Uses `CLOCK_MONOTONIC` (`os/clock :monotonic`) so NTP/chrony backward clock
# steps cannot extend timed windows, serialized via `flock(2)` on
# `/run/kikko/.airlock-state.lock`.
(defn- now-mono-ms
  []
  (math/floor (* (os/clock :monotonic) 1000)))

(defn encode-airlock-state-jdn
  "Serialize airlock TTL state into deterministic, strictly inert JDN."
  [st]
  (defn fmt-int [n] (string/format "%.0f" (math/floor n)))
  (defn fmt-port-map [m]
    (def ks (sort (filter valid-port-num? (keys (or m {})))))
    (if (= (length ks) 0)
      "{}"
      (string "{"
              (string/join
                (map (fn [p]
                       (def exp (get m p))
                       (string p " " (if (number? exp) (fmt-int exp) ":unbounded")))
                     ks)
                " ")
              "}")))
  (def ssh-st (get st :ssh))
  (def ssh-jdn
    (if (and (or (table? ssh-st) (struct? ssh-st)) (truthy? (get ssh-st :open)))
      (let [exp (get ssh-st :expires-mono-ms)]
        (string "{:open true :expires-mono-ms " (if (number? exp) (fmt-int exp) ":unbounded") "}"))
      "nil"))
  (string "{:schemaVersion 2 :ssh " ssh-jdn
          " :lan-tcp " (fmt-port-map (get st :lan-tcp))
          " :lan-udp " (fmt-port-map (get st :lan-udp))
          "}\n"))

(defn compute-airlock-restore-plan
  "Pure planner for `nft-sync sync`: given persisted `airlock-state.jdn` (or `nil`),
   current monotonic `now-ms`, and systemd unit flags `ssh-up?` / `localsend-up?`,
   returns `{:ssh {:open bool :ttl-ms (num|nil) :expired bool} :lan-tcp {port (num|:unbounded)} :lan-udp {port (num|:unbounded)}}`."
  [state now-ms ssh-up? localsend-up?]
  (def ssh-rec (when (or (table? state) (struct? state)) (get state :ssh)))
  (def ssh-plan
    (if (not ssh-up?)
      {:open false :ttl-ms nil :expired false}
      (if (and (or (table? ssh-rec) (struct? ssh-rec))
               (number? (get ssh-rec :expires-mono-ms)))
        (let [rem (- (math/floor (get ssh-rec :expires-mono-ms)) (math/floor now-ms))]
          (if (> rem 0)
            {:open true :ttl-ms (min rem max-duration-ms) :expired false}
            {:open false :ttl-ms nil :expired true}))
        {:open true :ttl-ms nil :expired false})))
  (defn plan-lan-map [raw-m]
    (def out @{})
    (when (or (table? raw-m) (struct? raw-m))
      (eachp [p exp] raw-m
        (when (valid-port-num? p)
          (cond
            (= exp :unbounded)
            (put out p :unbounded)

            (number? exp)
            (let [rem (- (math/floor exp) (math/floor now-ms))]
              (when (> rem 0)
                (put out p (min rem max-duration-ms))))))))
    out)
  (def tcp-plan (plan-lan-map (when (or (table? state) (struct? state)) (get state :lan-tcp))))
  (def udp-plan (plan-lan-map (when (or (table? state) (struct? state)) (get state :lan-udp))))
  (when localsend-up?
    (when (nil? (get tcp-plan 53317)) (put tcp-plan 53317 :unbounded))
    (when (nil? (get udp-plan 53317)) (put udp-plan 53317 :unbounded)))
  {:ssh ssh-plan :lan-tcp tcp-plan :lan-udp udp-plan})

(defn plan-nft-sync-ssh-op
  "Decide the exact `@ssh_allowed_ports` Netlink operation during `nft-sync sync`
   (handling `sshAutoStart = true` static elements so timed/closed windows are never promoted)."
  [ssh-plan cur-open?]
  (cond
    (not (get ssh-plan :open))
    :flush

    (number? (get ssh-plan :ttl-ms))
    [:replace (get ssh-plan :ttl-ms)]

    (not cur-open?)
    :open

    :noop))

(defn- airlock-state-paths
  [cfg]
  (def d (string (get cfg :run-dir "/run") "/kikko"))
  [d (string d "/airlock-state.jdn") (string d "/.airlock-state.lock")])

(defn- ensure-airlock-state-dir!
  [dir-path]
  (when (nil? (file-stat dir-path true))
    (def old-umask (os/umask 8r077))
    (defer (os/umask old-umask)
      (try (os/mkdir dir-path) ([_] nil))
      (try (os/chmod dir-path 8r700) ([_] nil))))
  (def dst (file-stat dir-path true))
  (and (not (nil? dst))
       (= (get dst :type) :directory)
       (= (get dst :uid) 0)
       (= (band (get dst :mode 0) 8r077) 0)))

(defn- with-airlock-state-lock
  [cfg body-fn]
  (def [dir-path _file-path lock-path] (airlock-state-paths cfg))
  (def fl-lock (sys-fn :flock-lock))
  (def fl-unlock (sys-fn :flock-unlock))
  (if (and (root?) fl-lock fl-unlock)
    (if (not (ensure-airlock-state-dir! dir-path))
      (do
        (eprint "kikko-ctl: refusing unlocked airlock state access (untrusted directory " dir-path ")")
        nil)
      (let [lfd (fl-lock lock-path true)]
        (if (nil? lfd)
          (do
            (eprint "kikko-ctl: warning — failed to acquire lock " lock-path)
            nil)
          (defer (fl-unlock lfd)
            (body-fn)))))
    (body-fn)))

(defn- load-airlock-state-unlocked
  [cfg]
  (def [dir-path file-path _lock-path] (airlock-state-paths cfg))
  (def dst (file-stat dir-path true))
  (when (or (nil? dst)
            (not= (get dst :type) :directory)
            (not= (get dst :uid) 0)
            (not= (band (get dst :mode 0) 8r077) 0))
    (break nil))
  (def fst (file-stat file-path true))
  (when (or (nil? fst)
            (not= (get fst :type) :file)
            (not= (get fst :uid) 0)
            (not= (band (get fst :mode 0) 8r077) 0))
    (break nil))
  (def raw
    (try
      (if-let [rf (sys-fn :read-root-file)]
        (rf file-path)
        (slurp file-path))
      ([_] nil)))
  (when (nil? raw)
    (break nil))
  (def parsed
    (try (parse-jdn raw) ([_] nil)))
  (when (or (not (or (table? parsed) (struct? parsed)))
            (not= (get parsed :schemaVersion) 2))
    (break nil))
  (def tcp-tbl @{})
  (eachp [k v] (or (get parsed :lan-tcp) {})
    (when (and (valid-port-num? k) (or (= v :unbounded) (number? v)))
      (put tcp-tbl k v)))
  (def udp-tbl @{})
  (eachp [k v] (or (get parsed :lan-udp) {})
    (when (and (valid-port-num? k) (or (= v :unbounded) (number? v)))
      (put udp-tbl k v)))
  @{:ssh (get parsed :ssh) :lan-tcp tcp-tbl :lan-udp udp-tbl})

(defn- load-airlock-state
  [cfg]
  (with-airlock-state-lock cfg (fn [] (load-airlock-state-unlocked cfg))))

(defn- save-airlock-state-unlocked!
  [cfg st]
  (when (not (root?))
    (break false))
  (def [dir-path file-path _lock-path] (airlock-state-paths cfg))
  (def old-umask (os/umask 8r077))
  (defer (os/umask old-umask)
    (when (not (ensure-airlock-state-dir! dir-path))
      (eprint "kikko-ctl: warning — refusing untrusted airlock state dir " dir-path)
      (break false))
    (def tmp-path (string file-path ".tmp-" (os/getpid)))
    (try
      (do
        (spit tmp-path (encode-airlock-state-jdn st))
        (os/chmod tmp-path 8r600)
        (os/rename tmp-path file-path)
        true)
      ([err]
        (try (os/rm tmp-path) ([_] nil))
        (eprint "kikko-ctl: warning — failed to persist " file-path ": " err)
        false))))

(defn- update-airlock-state!
  [cfg mutate-fn]
  (when (root?)
    (with-airlock-state-lock cfg
      (fn []
        (def st (or (load-airlock-state-unlocked cfg) @{:ssh nil :lan-tcp @{} :lan-udp @{}}))
        (mutate-fn st)
        (save-airlock-state-unlocked! cfg st)))))

(defn- handle-lan
  [cfg args]
  (def sub (or (get args 0) "status"))
  (case sub
    "status" (print-lan-status cfg)

    "up"
    (do
      (var target-raw nil)
      (var ttl nil)
      (var i 1)
      (while (< i (length args))
        (def a (get args i))
        (cond
          (or (= a "--ttl") (= a "-t"))
          (do
            (++ i)
            (def next-arg (get args i))
            (when (or (nil? next-arg) (not (valid-duration? next-arg)))
              (eprint "kikko-lan: '" a "' requires a valid duration (e.g. 15m, 30m, 1h)")
              (os/exit 2))
            (set ttl next-arg))
          (string/has-prefix? "--ttl=" a)
          (do
            (def dv (string/slice a 6))
            (when (not (valid-duration? dv))
              (eprint "kikko-lan: invalid duration '" dv "'")
              (os/exit 2))
            (set ttl dv))
          (and (nil? target-raw) (resolve-lan-spec a))
          (set target-raw a)
          (and (not (nil? target-raw)) (nil? ttl) (valid-duration? a))
          (set ttl a)
          (do
            (eprint "kikko-lan: unknown profile or option '" a "' (expected localsend, syncthing, tcp/<port>, udp/<port>, or port/<port>)")
            (os/exit 2)))
        (++ i))
      (def effective-target (or target-raw "localsend"))
      (def spec (resolve-lan-spec effective-target))
      (when (nil? spec)
        (eprint "kikko-lan: invalid target '" effective-target "'")
        (os/exit 2))
      (def ttl-ms (when ttl (duration-to-ms ttl)))
      (if (not (root?))
        (reexec-as-root cfg "lan" args)
        (do
          (def sc (bin-of cfg "systemctl" "systemctl"))
          (def nft-svc (run-capture [sc "start" "nftables.service"]))
          (when (not= (get nft-svc :exit-code) 0)
            (eprint "kikko-lan: failed to start nftables.service:\n" (get nft-svc :stderr))
            (os/exit 1))
          (def res (lan-open-spec! spec ttl-ms))
          (when (not (get res :ok))
            (eprint "kikko-lan: failed to open " (get spec :label) ": " (or (get res :error) "Netlink error"))
            (os/exit 1))
          (def exp-val (if ttl-ms (+ (now-mono-ms) ttl-ms) :unbounded))
          (update-airlock-state! cfg
            (fn [st]
              (each p (get spec :tcp) (put (get st :lan-tcp) p exp-val))
              (each p (get spec :udp) (put (get st :lan-udp) p exp-val))))
          (print (string "[KIKKO LAN AIRLOCK] OPEN — " (get spec :label)
                         " (tcp=" (describe (get spec :tcp)) ", udp=" (describe (get spec :udp)) ")"
                         (if ttl (string " open for " ttl " (kernel auto-expiry).")
                                 " open until 'kikko-lan down'."))))))

    "on"    (handle-lan cfg (array/concat @["up"] (array/slice args 1)))
    "open"  (handle-lan cfg (array/concat @["up"] (array/slice args 1)))
    "start" (handle-lan cfg (array/concat @["up"] (array/slice args 1)))

    "window"
    (do
      (when (> (length args) 3)
        (eprint "Usage: kikko-lan window [localsend|syncthing|tcp/<port>|udp/<port>|port/<port>] [15m]")
        (os/exit 2))
      (def a1 (get args 1))
      (def a2 (get args 2))
      (cond
        (nil? a1)
        (handle-lan cfg @["up" "localsend" "--ttl" "15m"])

        (and (valid-duration? a1) (nil? a2) (nil? (resolve-lan-spec a1)))
        (handle-lan cfg @["up" "localsend" "--ttl" a1])

        (handle-lan cfg @["up" a1 "--ttl" (or a2 "15m")])))

    "down"
    (do
      (when (> (length args) 2)
        (eprint "Usage: kikko-lan down [all|localsend|syncthing|tcp/<port>|udp/<port>|port/<port>]")
        (os/exit 2))
      (def target (or (get args 1) "all"))
      (when (and (not= target "all") (nil? (resolve-lan-spec target)))
        (eprint "kikko-lan: invalid target '" target "' (expected all, localsend, syncthing, tcp/<port>, udp/<port>, or port/<port>)")
        (os/exit 2))
      (if (not (root?))
        (reexec-as-root cfg "lan" @["down" target])
        (if (= target "all")
          (do
            (def res (lan-flush-all!))
            (when (not (get res :ok))
              (eprint "kikko-lan: failed to flush LAN app sets: " (or (get res :error) "Netlink error"))
              (os/exit 1))
            (update-airlock-state! cfg
              (fn [st]
                (put st :lan-tcp @{})
                (put st :lan-udp @{})))
            (print "[KIKKO LAN AIRLOCK] CLOSED — flushed all ports from @app_tcp_allowed_ports & @app_udp_allowed_ports."))
          (let [spec (resolve-lan-spec target)
                res  (lan-close-spec! spec)]
            (when (not (get res :ok))
              (eprint "kikko-lan: failed to close " (get spec :label) ": " (or (get res :error) "Netlink error"))
              (os/exit 1))
            (update-airlock-state! cfg
              (fn [st]
                (each p (get spec :tcp) (put (get st :lan-tcp) p nil))
                (each p (get spec :udp) (put (get st :lan-udp) p nil))))
            (print (string "[KIKKO LAN AIRLOCK] CLOSED — removed " (get spec :label) " from Host nftables."))))))

    "off"   (handle-lan cfg (array/concat @["down"] (array/slice args 1)))
    "close" (handle-lan cfg (array/concat @["down"] (array/slice args 1)))
    "stop"  (handle-lan cfg (array/concat @["down"] (array/slice args 1)))

    "toggle"
    (do
      (def target (or (get args 1) "localsend"))
      (def spec (resolve-lan-spec target))
      (when (nil? spec)
        (eprint "kikko-lan: invalid target '" target "'")
        (os/exit 2))
      (if (not (root?))
        (reexec-as-root cfg "lan" @["toggle" target])
        (if (lan-spec-open? spec)
          (handle-lan cfg @["down" target])
          (handle-lan cfg @["up" target]))))

    (do
      (print "Usage: kikko-lan [status | window [localsend|syncthing|tcp/<port>|udp/<port>|port/<port>] [15m] | up <target> [--ttl 15m] | down [target|all] | toggle [target]]")
      (os/exit (if (or (= sub "-h") (= sub "--help") (= sub "help")) 0 2)))))

(defn- count-dir-entries
  [p]
  (if (dir-exists? p)
    (try (length (os/dir p)) ([_] 0))
    0))

# -----------------------------------------------------------------------------
# `/tmp` `noexec` <-> `exec` Runtime Airlock (`kikko-tmp` / `kikko-ctl tmp`)
# -----------------------------------------------------------------------------
(defn parse-proc-mount-flags
  "Pure fallback parser extracting `{:readonly :nosuid :nodev :noexec}` for `mount-point` from `/proc/mounts` text."
  [mounts-text mount-point]
  (var found nil)
  (each ln (string/split "\n" (or mounts-text ""))
    (def cols (string/split " " (string/trim ln)))
    (when (and (>= (length cols) 4) (= (get cols 1) mount-point))
      (def opts @{})
      (each o (string/split "," (get cols 3))
        (put opts o true))
      (set found
           {:readonly (truthy? (get opts "ro"))
            :nosuid   (truthy? (get opts "nosuid"))
            :nodev    (truthy? (get opts "nodev"))
            :noexec   (truthy? (get opts "noexec"))})))
  found)

(defn- query-mount-flags
  [mount-point]
  (if-let [mf (sys-fn :mount-flags)]
    (mf mount-point)
    (when (file-exists? "/proc/mounts")
      (parse-proc-mount-flags (slurp "/proc/mounts") mount-point))))

(defn- stop-tmp-expiry-timer
  [cfg]
  (def sc (bin-of cfg "systemctl" "systemctl"))
  (run-capture [sc "stop" "kikko-tmp-window-expiry.timer" "kikko-tmp-window-expiry.service"])
  (run-capture [sc "reset-failed" "kikko-tmp-window-expiry.timer" "kikko-tmp-window-expiry.service"]))

(defn- set-tmp-exec!
  [allow-exec?]
  (if-let [rf (sys-fn :remount-tmp-exec)]
    (rf allow-exec?)
    (let [flag (if allow-exec? "exec" "noexec")
          r    (run-capture ["mount" "-o" (string "remount,bind,nodev,nosuid," flag) "/tmp"])]
      (if (= (get r :exit-code) 0)
        {:ok true :exec allow-exec?}
        {:ok false :error (string/trim (get r :stderr))}))))

(defn- print-tmp-status
  [cfg]
  (def mf (query-mount-flags "/tmp"))
  (def timer-active? (= (unit-state cfg "kikko-tmp-window-expiry.timer") "active"))
  (if (nil? mf)
    (print "/tmp Exec Airlock         : unknown (/tmp mount info unavailable)")
    (let [noexec? (truthy? (get mf :noexec))
          nosuid? (truthy? (get mf :nosuid))
          nodev?  (truthy? (get mf :nodev))
          flags-str (string/join
                      @[(if nodev? "nodev" "dev")
                        (if nosuid? "nosuid" "suid")
                        (if noexec? "noexec" "exec")]
                      ",")]
      (print (string "/tmp Exec Airlock         : "
                     (if noexec?
                       (string "LOCKED (" flags-str ")")
                       (string "OPEN (" flags-str
                               (if timer-active? ", timed window active — auto-restores noexec" ", until 'kikko-tmp down'")
                               ")")))))))

(defn- handle-tmp
  [cfg args]
  (def sub (or (get args 0) "status"))
  (case sub
    "status" (print-tmp-status cfg)

    "up"
    (do
      (var ttl nil)
      (var i 1)
      (while (< i (length args))
        (def a (get args i))
        (cond
          (or (= a "--ttl") (= a "-t"))
          (do
            (++ i)
            (def next-arg (get args i))
            (when (or (nil? next-arg) (not (valid-duration? next-arg)))
              (eprint "kikko-tmp: '" a "' requires a valid duration (e.g. 15m, 30m, 1h)")
              (os/exit 2))
            (set ttl next-arg))
          (string/has-prefix? "--ttl=" a)
          (do
            (def dv (string/slice a 6))
            (when (not (valid-duration? dv))
              (eprint "kikko-tmp: invalid duration '" dv "'")
              (os/exit 2))
            (set ttl dv))
          (and (nil? ttl) (valid-duration? a))
          (set ttl a)
          (do
            (eprint "kikko-tmp: unknown argument '" a "' (expected --ttl <duration> or duration like 15m)")
            (os/exit 2)))
        (++ i))
      (if (not (root?))
        (reexec-as-root cfg "tmp" args)
        (do
          (stop-tmp-expiry-timer cfg)
          (def res (set-tmp-exec! true))
          (when (not (get res :ok))
            (eprint "kikko-tmp: failed to remount /tmp with exec: " (or (get res :error) "mount error"))
            (os/exit 1))
          (when ttl
            (def timer-res
              (run-capture [(bin-of cfg "systemdRun" "systemd-run")
                            "--quiet"
                            "--collect"
                            "--unit=kikko-tmp-window-expiry"
                            (string "--on-active=" ttl)
                            (self-ctl-bin cfg) "--mode=tmp" "down"]))
            (when (not= (get timer-res :exit-code) 0)
              (set-tmp-exec! false)
              (eprint "kikko-tmp: failed to arm auto-relock timer (" ttl "); restored /tmp noexec:\n"
                      (get timer-res :stderr))
              (os/exit 1)))
          (print (string "[KIKKO /TMP AIRLOCK] OPEN — /tmp remounted nodev,nosuid,exec"
                         (if ttl
                           (string " for " ttl " (auto-restores noexec; run 'kikko-tmp down' to relock early).")
                           " until 'kikko-tmp down' or reboot."))))))

    "exec"  (handle-tmp cfg (array/concat @["up"] (array/slice args 1)))
    "on"    (handle-tmp cfg (array/concat @["up"] (array/slice args 1)))
    "open"  (handle-tmp cfg (array/concat @["up"] (array/slice args 1)))

    "window"
    (let [dur (or (get args 1) "15m")]
      (when (not (valid-duration? dur))
        (eprint "Usage: kikko-tmp window [15m|30m|1h]")
        (os/exit 2))
      (handle-tmp cfg @["up" "--ttl" dur]))

    "down"
    (if (not (root?))
      (reexec-as-root cfg "tmp" @["down"])
      (do
        (stop-tmp-expiry-timer cfg)
        (def res (set-tmp-exec! false))
        (when (not (get res :ok))
          (eprint "kikko-tmp: failed to restore /tmp noexec: " (or (get res :error) "mount error"))
          (os/exit 1))
        (print "[KIKKO /TMP AIRLOCK] LOCKED — /tmp remounted nodev,nosuid,noexec.")))

    "noexec" (handle-tmp cfg @["down"])
    "off"    (handle-tmp cfg @["down"])
    "close"  (handle-tmp cfg @["down"])
    "lock"   (handle-tmp cfg @["down"])

    "toggle"
    (if (not (root?))
      (reexec-as-root cfg "tmp" @["toggle"])
      (let [mf (query-mount-flags "/tmp")]
        (if (or (nil? mf) (truthy? (get mf :noexec)))
          (handle-tmp cfg @["up"])
          (handle-tmp cfg @["down"]))))

    (do
      (print "Usage: kikko-tmp [status | window [15m] | up [--ttl 15m] | exec | down | noexec | toggle]")
      (os/exit (if (or (= sub "-h") (= sub "--help") (= sub "help")) 0 2)))))

(defn- stop-expiry-timer
  [cfg]
  (def sc (bin-of cfg "systemctl" "systemctl"))
  (run-capture [sc "stop" "kikko-ssh-window-expiry.timer" "kikko-ssh-window-expiry.service"])
  (run-capture [sc "reset-failed" "kikko-ssh-window-expiry.timer" "kikko-ssh-window-expiry.service"]))

(defn- airlock-open!
  [cfg target-mode &opt ttl]
  (def cmd-name (if (= target-mode "sftp") "kikko-sftp" "kikko-ssh"))
  (def target-unit (airlock-unit-for-mode target-mode))
  (def other-unit  (if (= target-mode "sftp") "sshd.service" "sshd-sftp.service"))
  (def sshd-conf   (airlock-conf-for-mode target-mode))
  (def sc          (bin-of cfg "systemctl" "systemctl"))

  (def ttl-ms
    (when (and ttl (not= ttl ""))
      (def parsed-ms (duration-to-ms ttl))
      (when (nil? parsed-ms)
        (eprint cmd-name ": invalid duration '" ttl "' (expected e.g. 15m, 1h, 300s)")
        (os/exit 2))
      parsed-ms))

  (def port (get cfg :ssh-port))
  (def port-num (get cfg :ssh-port-num))
  (stop-expiry-timer cfg)

  (def nft-svc (run-capture [sc "start" "nftables.service"]))
  (when (not= (get nft-svc :exit-code) 0)
    (eprint cmd-name ": failed to ensure nftables.service is active:\n" (get nft-svc :stderr))
    (os/exit 1))

  # Stop conflicting posture unit cleanly first if switching (`ssh` <-> `sftp`)
  (run-capture [sc "stop" other-unit])

  (def ssh-svc (run-capture [sc "start" target-unit]))
  (when (not= (get ssh-svc :exit-code) 0)
    (eprint cmd-name ": failed to start " target-unit " (" sshd-conf "):\n" (get ssh-svc :stderr))
    (os/exit 1))

  # Single atomic `NFNL_MSG_BATCH` (`DELSETELEM` flush + `NEWSETELEM` port/timeout)
  (def open-res (nft-netlink-open! port-num ttl-ms true))
  (when (not (get open-res :ok))
    (run-capture [sc "stop" target-unit])
    (eprint cmd-name ": failed to open port " port " in @ssh_allowed_ports: "
            (or (get open-res :error) "unknown Netlink error"))
    (os/exit 1))

  (when ttl-ms
    (def timer-res
      (run-capture [(bin-of cfg "systemdRun" "systemd-run")
                    "--quiet"
                    "--collect"
                    "--unit=kikko-ssh-window-expiry"
                    (string "--on-active=" ttl)
                    (self-ctl-bin cfg) (string "--mode=" target-mode) "down"]))
    (when (not= (get timer-res :exit-code) 0)
      (nft-netlink-flush!)
      (run-capture [sc "stop" target-unit])
      (update-airlock-state! cfg (fn [st] (put st :ssh nil)))
      (eprint cmd-name ": failed to arm expiry timer (" ttl "); airlock closed:\n" (get timer-res :stderr))
      (os/exit 1)))

  (update-airlock-state! cfg
    (fn [st]
      (put st :ssh {:open true
                    :expires-mono-ms (if ttl-ms (+ (now-mono-ms) ttl-ms) :unbounded)})))

  (if (= target-mode "sftp")
    (print (string "[KIKKO AIRLOCK // SFTP-ONLY] OPEN — " target-unit " active (" sshd-conf
                   ": strict chrooted sftp dropbox only; admin SSH disabled), tcp/" port
                   (if ttl-ms (string " open for " ttl) " open until 'kikko-sftp down'")
                   " in @ssh_allowed_ports."))
    (print (string "[KIKKO AIRLOCK // SSH+SFTP] OPEN — " target-unit " active (" sshd-conf
                   ": admin login/exec + chrooted sftp), tcp/" port
                   (if ttl-ms (string " open for " ttl) " open until 'kikko-ssh down'")
                   " in @ssh_allowed_ports."))))

(defn- airlock-close!
  [cfg]
  (def port (get cfg :ssh-port))
  (stop-expiry-timer cfg)
  (nft-netlink-flush!)
  (update-airlock-state! cfg (fn [st] (put st :ssh nil)))
  (run-capture [(bin-of cfg "systemctl" "systemctl") "stop" "sshd.service" "sshd-sftp.service"])
  (print (string "[KIKKO AIRLOCK] CLOSED — tcp/" port
                 " removed from @ssh_allowed_ports and sshd/sshd-sftp stopped.")))

(defn- restore-dumped-set-elems!
  [set-name elems]
  (each el elems
    (def p (get el :port))
    (def tmo-ms (get el :timeout-ms))
    (def exp-ms (get el :expires-ms))
    # Never promote an already-expiring element (`timeout-ms` set, `expires-ms <= 0`) to permanent `nil`!
    # Emit `:del` before `:add` so an element recreated by `nft-sync` with a different TTL does not `-EEXIST`.
    (def res
      (cond
        (and (number? exp-ms) (> exp-ms 0))
        (nft-netlink-exec-ops! @[{:set set-name :op :del :ports [p]}
                                 {:set set-name :op :add :ports [p] :ttl-ms exp-ms}])

        (nil? tmo-ms)
        (nft-netlink-exec-ops! @[{:set set-name :op :del :ports [p]}
                                 {:set set-name :op :add :ports [p] :ttl-ms nil}])

        {:ok true}))
    (when (not (get res :ok))
      (eprint "kikko-ctl: warning — failed to restore port " p " in @" set-name ": "
              (or (get res :error) "Netlink error")))))

(defn- airlock-reload!
  [cfg &opt throw-on-err?]
  (def pre-mode (active-airlock-mode cfg))
  (def port (get cfg :ssh-port))
  (def port-num (get cfg :ssh-port-num))
  (def pre-st
    (when pre-mode
      (nft-netlink-status port-num)))
  (def pre-open? (and (not (nil? pre-st)) (truthy? (get pre-st :open))))
  (def pre-exp-ms (when pre-open? (get pre-st :expires-ms)))
  (def pre-app-tcp (get (nft-netlink-dump-set "app_tcp_allowed_ports") :elems []))
  (def pre-app-udp (get (nft-netlink-dump-set "app_udp_allowed_ports") :elems []))
  (def r (run-capture [(bin-of cfg "systemctl" "systemctl") "reload-or-restart" "nftables.service"]))
  (when (not= (get r :exit-code) 0)
    (def msg (string "nftables reload failed: " (string/trim (get r :stderr))))
    (if throw-on-err?
      (error msg)
      (do
        (eprint "kikko-ssh: " msg)
        (os/exit 1))))
  (restore-dumped-set-elems! "app_tcp_allowed_ports" pre-app-tcp)
  (restore-dumped-set-elems! "app_udp_allowed_ports" pre-app-udp)
  (def cur-mode (active-airlock-mode cfg))
  (def persisted (load-airlock-state cfg))
  (def plan (compute-airlock-restore-plan persisted (now-mono-ms) (truthy? cur-mode) false))
  (def ssh-plan (get plan :ssh))
  (cond
    (or (not cur-mode) (not pre-open?) (get ssh-plan :expired))
    (do
      (nft-netlink-flush!)
      (print "[KIKKO AIRLOCK] nftables reloaded; SSH/SFTP airlock remains closed."))

    (do
      (def keep-ms
        (cond
          (and (number? pre-exp-ms) (> pre-exp-ms 0)) pre-exp-ms
          (number? (get ssh-plan :ttl-ms))            (get ssh-plan :ttl-ms)
          nil))
      (def open-res (nft-netlink-open! port-num keep-ms true))
      (when (not (get open-res :ok))
        (def msg (string "nftables reloaded, but failed to re-open port " port " in @ssh_allowed_ports: "
                         (or (get open-res :error) "unknown Netlink error")))
        (if throw-on-err?
          (error msg)
          (do
            (eprint "kikko-ssh: " msg)
            (os/exit 1))))
      (print (string "[KIKKO AIRLOCK] nftables reloaded; tcp/" port " kept open for active "
                     (string/ascii-upper cur-mode) " airlock"
                     (if keep-ms
                       (string " (TTL preserved: " (format-seconds-human (math/ceil (/ keep-ms 1000))) ").")
                       "."))))))

(defn unit-active-or-starting?
  "Return true when a systemd unit is `active`, `activating` (e.g. inside `ExecStartPost`),
   or `reloading` (e.g. inside `ExecReload`)."
  [st]
  (or (= st "active") (= st "activating") (= st "reloading")))

(defn- handle-nft-sync
  "Stateless systemd `ExecStartPost` / `ExecStopPost` / `ExecReload` hook synchronizing
   `sshd.service`, `sshd-sftp.service`, `kikko-app-vm@app-localsend.service`, and
   `nftables.service` with `@ssh_allowed_ports` and `@app_{tcp,udp}_allowed_ports` over Netlink."
  [cfg args]
  (def action (or (get args 0) "sync"))
  (def instance (or (get args 1) ""))
  (def port-num (get cfg :ssh-port-num))
  (def states (batch-unit-states cfg @["nftables.service"
                                       "sshd.service"
                                       "sshd-sftp.service"
                                       "kikko-app-vm@app-localsend.service"]))
  (def nft-ready? (unit-active-or-starting? (get states "nftables.service")))
  (def ssh-up? (or (unit-active-or-starting? (get states "sshd.service"))
                   (unit-active-or-starting? (get states "sshd-sftp.service"))))
  (def localsend-up? (unit-active-or-starting? (get states "kikko-app-vm@app-localsend.service")))
  (case action
    "open"
    (when nft-ready?
      (nft-netlink-open! port-num nil false))

    "close"
    (when (and nft-ready? (not ssh-up?))
      (nft-netlink-flush!)
      (update-airlock-state! cfg (fn [st] (put st :ssh nil))))

    "app-open"
    (when (and nft-ready? (or (= instance "app-localsend") (= instance "localsend")))
      (lan-open-spec! (resolve-lan-spec "localsend") nil))

    "app-close"
    (when (and nft-ready?
               (or (= instance "app-localsend") (= instance "localsend"))
               (not localsend-up?))
      (def ls-spec (resolve-lan-spec "localsend"))
      (lan-close-spec! ls-spec)
      (update-airlock-state! cfg
        (fn [st]
          (each p (get ls-spec :tcp) (put (get st :lan-tcp) p nil))
          (each p (get ls-spec :udp) (put (get st :lan-udp) p nil)))))

    "sync"
    (do
      (def persisted (load-airlock-state cfg))
      (def plan (compute-airlock-restore-plan persisted (now-mono-ms) ssh-up? localsend-up?))
      (def ssh-plan (get plan :ssh))
      (def cur (nft-netlink-status port-num))
      (when (get cur :ok)
        (def ssh-op (plan-nft-sync-ssh-op ssh-plan (truthy? (get cur :open))))
        (cond
          (= ssh-op :flush)
          (when (get cur :open)
            (nft-netlink-flush!))

          (and (indexed? ssh-op) (= (first ssh-op) :replace))
          (nft-netlink-open! port-num (get ssh-op 1) true)

          (= ssh-op :open)
          (nft-netlink-open! port-num nil false)))
      (def tcp-d (nft-netlink-dump-set "app_tcp_allowed_ports"))
      (def udp-d (nft-netlink-dump-set "app_udp_allowed_ports"))
      (def cur-tcp (present-ports-map tcp-d))
      (def cur-udp (present-ports-map udp-d))
      (def lan-ops @[])
      (eachp [p ttl] (get plan :lan-tcp)
        (when (not (get cur-tcp p))
          (array/push lan-ops {:set "app_tcp_allowed_ports" :op :del :ports [p]})
          (array/push lan-ops {:set "app_tcp_allowed_ports" :op :add :ports [p]
                               :ttl-ms (if (= ttl :unbounded) nil ttl)})))
      (eachp [p ttl] (get plan :lan-udp)
        (when (not (get cur-udp p))
          (array/push lan-ops {:set "app_udp_allowed_ports" :op :del :ports [p]})
          (array/push lan-ops {:set "app_udp_allowed_ports" :op :add :ports [p]
                               :ttl-ms (if (= ttl :unbounded) nil ttl)})))
      (when (> (length lan-ops) 0)
        (def lres (nft-netlink-exec-ops! lan-ops))
        (when (not (get lres :ok))
          (eprint "kikko-ctl nft-sync: warning — failed to restore LAN airlock ports: "
                  (or (get lres :error) "Netlink error")))))

    nil)
  0)

(defn- print-ssh-status
  [cfg]
  (def states (batch-unit-states cfg @["sshd.service" "sshd-sftp.service" "nftables.service"]))
  (def sshd-st (get states "sshd.service" "inactive"))
  (def sftp-st (get states "sshd-sftp.service" "inactive"))
  (def nft-st  (get states "nftables.service" "inactive"))
  (def cur-mode
    (cond
      (= sftp-st "active") "sftp"
      (= sshd-st "active") "ssh"
      nil))
  (def set-st (nft-ssh-set-status cfg cur-mode))
  (def uploads (count-dir-entries (get cfg :sftp-upload-dir)))
  (def posture
    (cond
      (= cur-mode "sftp")
      "SFTP-ONLY (sshd-sftp.service / /etc/ssh/sshd_config_sftp — strict chrooted dropbox; admin SSH disabled)"
      (= cur-mode "ssh")
      "SSH+SFTP (sshd.service / /etc/ssh/sshd_config — admin login/exec + chrooted sftp dropbox)"
      "closed"))
  (print (string "SSH Daemon (sshd.service) : " sshd-st "  |  SFTP Daemon (sshd-sftp.service): " sftp-st))
  (print (string "Airlock Posture           : " posture))
  (print (string "Firewall (nftables)       : " nft-st))
  (print (string "Airlock (@ssh_allowed)    : " (get set-st :detail)))
  (print (string "Chrooted SFTP Dropbox     : " (get cfg :sftp-upload-dir) " (" uploads " item(s))")))

(defn- render-dashboard
  [cfg]
  (def etc-dir (get cfg :etc-kikko-dir))
  (def run-dir (get cfg :run-dir))
  (print "==================================================================")
  (print (string " KIKKO WORKSTATION CONTROL CENTER // " (string/ascii-upper (get cfg :host-name))))
  (print "==================================================================")
  (print "")
  (print "[SSH & CHROOTED SFTP AIRLOCK]")
  (print-ssh-status cfg)
  (print-lan-status cfg)
  (print-tmp-status cfg)
  (print "")
  (print "[SANDBOX GUEST VMs]")
  (def vm-ids (get cfg :vm-ids))
  (def vm-states (batch-unit-states cfg (map |(string "ai-vm@" $ ".service") vm-ids)))
  (each vm vm-ids
    (def raw-st (get vm-states (string "ai-vm@" vm ".service") "inactive"))
    (def st (if (and (= raw-st "active") (vm-pending-update? etc-dir run-dir vm)) "ACTIVE*" raw-st))
    (print (string "  " vm (string/repeat " " (max 1 (- 14 (length vm)))) ": " st)))
  (def apps (get cfg :app-aliases))
  (when (> (length apps) 0)
    (print "")
    (print "[ISOLATED APP VMs]")
    (def app-states (batch-unit-states cfg (map |(string "kikko-app-vm@app-" $ ".service") apps)))
    (each app apps
      (def app-key (string "app-" app))
      (def raw-st (get app-states (string "kikko-app-vm@" app-key ".service") "inactive"))
      (def st (if (and (= raw-st "active") (app-vm-pending-update? etc-dir run-dir app-key)) "ACTIVE*" raw-st))
      (print (string "  " app-key (string/repeat " " (max 1 (- 14 (length app-key)))) ": " st))))
  (print "")
  (def fs-name (get-in cfg [:storage :filesystem] "bcachefs"))
  (def root-snaps? (get-in cfg [:storage :supports-root-snapshots] true))
  (def zfs-ds (get-in cfg [:storage :zfs-root-dataset] ""))
  (print (string "[ROOT SNAPSHOTS (" (string/ascii-upper fs-name) ")]"))
  (cond
    (and (= fs-name "zfs") (not= zfs-ds ""))
    (print (string "  dataset     : " zfs-ds " (run 'kikko-ctl snapshot list')"))

    (not root-snaps?)
    (print (string "  root CoW snapshots unavailable on " fs-name " (VM checkpoints use " (ckpt-backend-of cfg) ")"))

    (dir-exists? "/.snapshots")
    (print (string "  /.snapshots : " (count-dir-entries "/.snapshots") " snapshot(s) (root-only 0700)"))

    (print "  /.snapshots : not mounted / unavailable")))

(defn- handle-airlock
  [cfg target-mode args]
  (def cmd-name (if (= target-mode "sftp") "kikko-sftp" "kikko-ssh"))
  (def sub (or (get args 0) "status"))
  (case sub
    "status" (print-ssh-status cfg)

    "up"
    (do
      (var ttl nil)
      (var i 1)
      (while (< i (length args))
        (def a (get args i))
        (cond
          (or (= a "--ttl") (= a "-t"))
          (do
            (++ i)
            (def next-arg (get args i))
            (when (or (nil? next-arg) (= next-arg "") (string/has-prefix? "-" next-arg))
              (eprint cmd-name ": option '" a "' requires a duration argument (e.g. 30m, 1h)")
              (os/exit 2))
            (when (not (valid-duration? next-arg))
              (eprint cmd-name ": invalid duration '" next-arg "' (expected e.g. 15m, 1h, 300s)")
              (os/exit 2))
            (set ttl next-arg))
          (string/has-prefix? "--ttl=" a)
          (do
            (def dur-val (string/slice a 6))
            (when (not (valid-duration? dur-val))
              (eprint cmd-name ": invalid duration '" dur-val "' (expected e.g. 15m, 1h, 300s)")
              (os/exit 2))
            (set ttl dur-val))
          (valid-duration? a)
          (set ttl a)
          (do (eprint cmd-name ": unknown option '" a "'") (os/exit 2)))
        (++ i))
      (if (not (root?))
        (reexec-as-root cfg target-mode args)
        (airlock-open! cfg target-mode ttl)))

    "on"     (handle-airlock cfg target-mode (array/concat @["up"] (array/slice args 1)))
    "open"   (handle-airlock cfg target-mode (array/concat @["up"] (array/slice args 1)))
    "start"  (handle-airlock cfg target-mode (array/concat @["up"] (array/slice args 1)))

    "window"
    (do
      (def dur (or (get args 1) "30m"))
      (handle-airlock cfg target-mode @["up" "--ttl" dur]))

    "down"
    (if (not (root?))
      (reexec-as-root cfg target-mode @["down"])
      (airlock-close! cfg))

    "off"    (handle-airlock cfg target-mode @["down"])
    "close"  (handle-airlock cfg target-mode @["down"])
    "stop"   (handle-airlock cfg target-mode @["down"])

    "toggle"
    (if (not (root?))
      (reexec-as-root cfg target-mode @["toggle"])
      (if (= (active-airlock-mode cfg) target-mode)
        (airlock-close! cfg)
        (airlock-open! cfg target-mode nil)))

    "reload"
    (if (not (root?))
      (reexec-as-root cfg target-mode @["reload"])
      (airlock-reload! cfg))

    (do
      (print "Usage: " cmd-name " [status | up [--ttl 30m] | window [30m] | down | toggle | reload]")
      (os/exit (if (or (= sub "-h") (= sub "--help") (= sub "help")) 0 2)))))

# =============================================================================
# 2c. WIREGUARD SERVER ROUTING, NFTABLES INCLUDES & DNSCRYPT-PROXY LISTENER
# =============================================================================

(defn valid-wg-dns-addr?
  "Validate a `dnscrypt-proxy` WireGuard listen address (`IPv4:PORT` or `[IPv6]:PORT`,
   with valid 0..255 IPv4 octets and TCP/UDP port 1..65535)."
  [addr]
  (when (or (not (string? addr)) (= addr "") (> (length addr) 64))
    (break false))
  (def ipv4-m
    (peg/match '(* (<- (between 1 3 (range "09"))) "."
                   (<- (between 1 3 (range "09"))) "."
                   (<- (between 1 3 (range "09"))) "."
                   (<- (between 1 3 (range "09"))) ":"
                   (<- (between 1 5 (range "09"))) -1)
               addr))
  (when ipv4-m
    (def octs (array/slice ipv4-m 0 4))
    (def port (scan-number (get ipv4-m 4)))
    (break (and (number? port) (>= port 1) (<= port 65535)
                (all (fn [o] (let [n (scan-number o)] (and (number? n) (>= n 0) (<= n 255)))) octs))))
  (def ipv6-m
    (peg/match '(* "[" (<- (between 2 45 (+ (range "09" "af" "AF") ":" "."))) "]:"
                   (<- (between 1 5 (range "09"))) -1)
               addr))
  (when ipv6-m
    (def host (get ipv6-m 0))
    (def port (scan-number (get ipv6-m 1)))
    (break (and (not (nil? (string/find ":" host)))
                (number? port) (>= port 1) (<= port 65535))))
  false)

(def- dnscrypt-listen-addrs-peg
  (peg/compile
    ~{:hws (any (set " \t"))
      :comment (* "#" (any (if-not "\n" 1)))
      :ws (any (choice (set " \t\r\n") :comment))
      :qstr (* "\"" (capture (any (choice (* "\\" 1) (if-not "\"" 1)))) "\"")
      :sstr (* "'" (capture (any (if-not "'" 1))) "'")
      :mlq (* "\"\"\"" (any (choice (* "\\" 1) (if-not "\"\"\"" 1))) "\"\"\"")
      :mls (* "'''" (any (if-not "'''" 1)) "'''")
      :skip-str (choice :mlq :mls
                        (* "\"" (any (choice (* "\\" 1) (if-not "\"" 1))) "\"")
                        (* "'" (any (if-not "'" 1)) "'"))
      :item (choice :qstr :sstr)
      :la (group (* :hws (position) "listen_addresses" :hws "=" :ws "["
                    (group (any (* :ws :item :ws (opt ","))))
                    :ws "]" (position)))
      :non-la-line (choice (* (some (choice :comment :skip-str (if-not "\n" 1))) (opt "\n"))
                           "\n")
      :main (any (choice (* :la (any (choice :comment (if-not "\n" 1))) (opt "\n"))
                         :non-la-line))}))

(defn rewrite-dnscrypt-listen-addrs
  "Purely rewrite `dnscrypt-proxy` TOML `listen_addresses = [...]` to include `wg-addr`
   (line-anchored, skips TOML strings & comments, idempotent, and preserves `127.0.0.1:53` on fallback)."
  [src wg-addr]
  (def hits (peg/match dnscrypt-listen-addrs-peg src))
  (if (and hits (> (length hits) 0))
    (let [[s0 items s1] (get hits 0)
          present? (truthy? (some |(= $ wg-addr) items))
          all-items (if present? items (array/concat @[] items @[wg-addr]))
          rendered (string "listen_addresses = ["
                           (string/join (map |(string/format "%q" $) all-items) ", ")
                           "]")]
      (string (string/slice src 0 s0) rendered (string/slice src s1)))
    (let [fallback-items (if (= wg-addr "127.0.0.1:53") [wg-addr] ["127.0.0.1:53" wg-addr])]
      (string "listen_addresses = ["
              (string/join (map |(string/format "%q" $) fallback-items) ", ")
              "]\n" src))))

(defn- write-sysctl-proc!
  "Write `val` directly to a `/proc/sys/...` kernel sysctl node without spawning `sysctl(8)`."
  [proc-path val]
  (try
    (do
      (def f (file/open proc-path :w))
      (when (nil? f) (break false))
      (defer (file/close f)
        (file/write f (string val "\n"))
        (file/flush f))
      true)
    ([_] false)))

(defn- read-sysctl-proc
  [proc-path]
  (try
    (string/trim (slurp proc-path))
    ([_] nil)))

(defn- ensure-dir-mode!
  [dir mode]
  (def segs (filter |(not= $ "") (string/split "/" dir)))
  (var cur "")
  (each seg segs
    (set cur (string cur "/" seg))
    (when (not (dir-exists? cur))
      (os/mkdir cur)))
  (try (os/chmod dir mode) ([_] nil)))

(defn- atomic-write-file-mode!
  [path content mode]
  (def tmp (string path ".tmp." (os/getpid)))
  (spit tmp content)
  (try (os/chmod tmp mode) ([_] nil))
  (os/rename tmp path))

(defn- atomic-symlink!
  [target link-path]
  (def tmp (string link-path ".tmp." (os/getpid)))
  (try (os/rm tmp) ([_] nil))
  (os/symlink target tmp)
  (os/rename tmp link-path))

(def- wg-include-pairs
  [["/etc/nftables/wireguard/constants/wireguard.nft"
    "/etc/nftables/includes/constants/wireguard.nft"]
   ["/etc/nftables/wireguard/table/wireguard.nft"
    "/etc/nftables/includes/table/wireguard.nft"]
   ["/etc/nftables/wireguard/table/inet/filter/forward/wireguard.nft"
    "/etc/nftables/includes/table/inet/filter/forward/wireguard.nft"]
   ["/etc/nftables/wireguard/table/inet/filter/input/wireguard.nft"
    "/etc/nftables/includes/table/inet/filter/input/wireguard.nft"]])

(def- wg-cleanup-links
  ["/etc/nftables/includes/constants/wireguard.nft"
   "/etc/nftables/includes/table/wireguard.nft"
   "/etc/nftables/includes/table/ip/filter/forward/wireguard.nft"
   "/etc/nftables/includes/table/ip/filter/input/wireguard.nft"
   "/etc/nftables/includes/table/inet/filter/forward/wireguard.nft"
   "/etc/nftables/includes/table/inet/filter/input/wireguard.nft"])

(defn- wg-disable-forwarding-sysctls!
  []
  (each [p v] [["/proc/sys/net/ipv4/ip_forward" "0"]
               ["/proc/sys/net/ipv4/conf/all/forwarding" "0"]
               ["/proc/sys/net/ipv4/ip_dynaddr" "0"]
               ["/proc/sys/net/ipv6/conf/all/forwarding" "0"]]
    (when (file-exists? p)
      (write-sysctl-proc! p v))))

(defn- wg-up!
  [cfg listen-addr]
  (when (not (valid-wg-dns-addr? listen-addr))
    (eprint "kikko-wg-server-up: invalid DNS listen address '" listen-addr
            "' (expected IPv4:PORT or [IPv6]:PORT, e.g. 10.192.122.1:53)")
    (os/exit 2))

  (def nft-conf (try (slurp "/etc/nftables.conf") ([_] "")))
  (when (nil? (string/find "/etc/nftables/includes/" nft-conf))
    (eprint "kikko-wg-server-up: /etc/nftables.conf has includes disabled; set system.enableNftIncludes = true in /etc/nixos/kikko.nix and rebuild first.")
    (os/exit 1))

  (each [src _] wg-include-pairs
    (when (not (file-exists? src))
      (eprint "kikko-wg-server-up: required WireGuard nftables include is missing: " src)
      (os/exit 1)))

  # 1. Load kernel modules when modular (no-op when built in via mkHostHardenedKconfig)
  (def modprobe-bin (bin-of cfg "modprobe" "modprobe"))
  (each m ["wireguard" "nft_nat" "nft_masq" "nft_chain_nat"]
    (try (run-capture [modprobe-bin m]) ([_] nil)))

  # 2. Enable IPv4 (and optional IPv6) packet forwarding directly via `/proc/sys`
  (each [p v] [["/proc/sys/net/ipv4/ip_forward" "1"]
               ["/proc/sys/net/ipv4/conf/all/forwarding" "1"]
               ["/proc/sys/net/ipv4/ip_dynaddr" "7"]]
    (when (not (write-sysctl-proc! p v))
      (wg-disable-forwarding-sysctls!)
      (eprint "kikko-wg-server-up: failed to write " p "=" v)
      (os/exit 1)))
  (when (file-exists? "/proc/sys/net/ipv6/conf/all/forwarding")
    (write-sysctl-proc! "/proc/sys/net/ipv6/conf/all/forwarding" "1"))

  # 3. Atomically activate WireGuard nftables includes
  (each d ["/etc/nftables/includes/constants"
           "/etc/nftables/includes/table"
           "/etc/nftables/includes/table/inet/filter/forward"
           "/etc/nftables/includes/table/inet/filter/input"]
    (ensure-dir-mode! d 8r750))
  (each [src dst] wg-include-pairs
    (atomic-symlink! src dst))

  # 4. Reload nftables in-process while preserving live @ssh_allowed_ports / @app_*_allowed_ports sets
  #    Roll back symlinks and forwarding sysctls if nftables reload fails.
  (try
    (airlock-reload! cfg true)
    ([err]
      (each lnk wg-cleanup-links (try (os/rm lnk) ([_] nil)))
      (wg-disable-forwarding-sysctls!)
      (eprint "kikko-wg-server-up: " err " (rolled back WireGuard includes and forwarding sysctls)")
      (os/exit 1)))

  # 5. Bind dnscrypt-proxy onto `listen-addr` via an ephemeral `/run` systemd drop-in
  (def base-toml
    (cond
      (file-exists? "/etc/dnscrypt-proxy/kikko-base.toml") "/etc/dnscrypt-proxy/kikko-base.toml"
      (and (not= (get cfg :dnscrypt-base-toml "") "")
           (file-exists? (get cfg :dnscrypt-base-toml))) (get cfg :dnscrypt-base-toml)
      nil))
  (when base-toml
    (ensure-dir-mode! "/run/kikko-wireguard" 8r755)
    (ensure-dir-mode! "/run/systemd/system/dnscrypt-proxy.service.d" 8r755)
    (def rendered (rewrite-dnscrypt-listen-addrs (slurp base-toml) listen-addr))
    (atomic-write-file-mode! "/run/kikko-wireguard/dnscrypt-proxy.toml" rendered 8r644)
    (def dnscrypt-bin (bin-of cfg "dnscryptProxy" "dnscrypt-proxy"))
    (def dropin
      (string "[Service]\n"
              "BindReadOnlyPaths=/run/kikko-wireguard/dnscrypt-proxy.toml\n"
              "ExecStart=\n"
              "ExecStart=" dnscrypt-bin " -config /run/kikko-wireguard/dnscrypt-proxy.toml\n"))
    (atomic-write-file-mode! "/run/systemd/system/dnscrypt-proxy.service.d/kikko-wireguard.conf" dropin 8r644)
    (def sc (bin-of cfg "systemctl" "systemctl"))
    (def dr (run-capture [sc "daemon-reload"]))
    (when (not= (get dr :exit-code) 0)
      (eprint "kikko-wg-server-up: systemctl daemon-reload failed:\n" (get dr :stderr))
      (os/exit 1))
    (def rr (run-capture [sc "restart" "dnscrypt-proxy.service"]))
    (when (not= (get rr :exit-code) 0)
      (eprint "kikko-wg-server-up: systemctl restart dnscrypt-proxy.service failed:\n" (get rr :stderr))
      (os/exit 1)))
  (print "[KIKKO WG] WireGuard server routing, nftables includes, and dnscrypt-proxy (" listen-addr ") enabled."))

(defn- wg-down!
  [cfg]
  # 1. Remove WireGuard nftables includes & reload while preserving live airlocks
  (each lnk wg-cleanup-links
    (try (os/rm lnk) ([_] nil)))
  (try (airlock-reload! cfg true)
       ([err] (eprint "kikko-wg-server-down: warning — " err)))

  # 2. Restore Host non-router forwarding defaults directly via `/proc/sys`
  (wg-disable-forwarding-sysctls!)

  # 3. Restore stock NixOS dnscrypt-proxy listener (127.0.0.1:53 only)
  (def dropin-path "/run/systemd/system/dnscrypt-proxy.service.d/kikko-wireguard.conf")
  (def had-dropin? (or (file-exists? dropin-path) (dir-exists? "/run/kikko-wireguard")))
  (when had-dropin?
    (try (os/rm dropin-path) ([_] nil))
    (try (os/rm "/run/kikko-wireguard/dnscrypt-proxy.toml") ([_] nil))
    (try (os/rmdir "/run/kikko-wireguard") ([_] nil))
    (def sc (bin-of cfg "systemctl" "systemctl"))
    (run-capture [sc "daemon-reload"])
    (run-capture [sc "restart" "dnscrypt-proxy.service"]))
  (print "[KIKKO WG] WireGuard server routing disabled; non-router sysctls and stock dnscrypt-proxy restored."))

(defn- print-wg-status
  [cfg]
  (def ip-fwd (or (read-sysctl-proc "/proc/sys/net/ipv4/ip_forward") "?"))
  (def all-fwd (or (read-sysctl-proc "/proc/sys/net/ipv4/conf/all/forwarding") "?"))
  (def links-str
    (if (root?)
      (let [active-links (length (filter (fn [[_ dst]] (not (nil? (os/lstat dst)))) wg-include-pairs))]
        (string active-links "/" (length wg-include-pairs) " active"))
      (string "(root required to inspect /etc/nftables/includes — run '" (get cfg :priv-cmd "sudo") " kikko-ctl wg status')")))
  (def dropin? (file-exists? "/run/systemd/system/dnscrypt-proxy.service.d/kikko-wireguard.conf"))
  (def dns-st (unit-state cfg "dnscrypt-proxy.service"))
  (print "Kikko WireGuard Server Routing Status:")
  (print (string "  IPv4 forwarding : ip_forward=" ip-fwd " conf.all.forwarding=" all-fwd))
  (print (string "  nftables links  : " links-str))
  (print (string "  dnscrypt-proxy  : " dns-st (if dropin? " (WireGuard drop-in active)" " (stock 127.0.0.1:53)"))))

(defn- handle-wg
  [cfg args]
  (def sub (or (get args 0) "status"))
  (case sub
    "status" (print-wg-status cfg)
    "up"
    (do
      (def listen-addr (or (get args 1) "10.192.122.1:53"))
      (if (not (root?))
        (reexec-as-root cfg "wg" @["up" listen-addr])
        (wg-up! cfg listen-addr)))
    "down"
    (if (not (root?))
      (reexec-as-root cfg "wg" @["down"])
      (wg-down! cfg))
    (do
      (print "Usage: kikko-ctl wg [status | up [10.192.122.1:53] | down]")
      (os/exit (if (or (= sub "-h") (= sub "--help") (= sub "help")) 0 2)))))

(defn- handle-snapshot
  [cfg args]
  (def sub (or (get args 0) "list"))
  (def fs-name (get-in cfg [:storage :filesystem] "bcachefs"))
  (def root-snaps? (get-in cfg [:storage :supports-root-snapshots] true))
  (def zfs-ds (get-in cfg [:storage :zfs-root-dataset] ""))
  (case sub
    "list"
    (cond
      (not root-snaps?)
      (print (string "Root filesystem (" fs-name ") does not support atomic CoW root snapshots; use 'ai-vm-ctl checkpoint' for Guest VM checkpoints."))

      (not (root?))
      (reexec-as-root cfg "ctl" @["snapshot" "list"])

      (and (= fs-name "zfs") (not= zfs-ds ""))
      (let [zr (run-capture [(bin-of cfg "zfs" "zfs") "list" "-H" "-o" "name,creation,used" "-t" "snapshot" "-r" zfs-ds])
            lines (filter |(not= (string/trim $) "") (string/split "\n" (get zr :stdout "")))]
        (if (or (not= (get zr :exit-code) 0) (= (length lines) 0))
          (print (string "No ZFS snapshots on " zfs-ds "."))
          (each ln lines (print "  " ln))))

      (dir-exists? "/.snapshots")
      (do
        (def entries (sort (os/dir "/.snapshots")))
        (if (= (length entries) 0)
          (print "No snapshots in /.snapshots.")
          (each e entries (print "  /.snapshots/" e))))

      (print "/.snapshots does not exist on this host."))

    "create"
    (do
      (def snap-label (or (get args 1) "manual"))
      (when (not (valid-snap-label? snap-label))
        (eprint "kikko-ctl: invalid snapshot label '" snap-label "' (start with [A-Za-z0-9] and use [A-Za-z0-9._-]+ without '..' or '/')")
        (os/exit 2))
      (when (not root-snaps?)
        (eprint "kikko-ctl: root filesystem '" fs-name "' does not support atomic CoW root snapshots (use 'ai-vm-ctl checkpoint' for Guest VM checkpoints)")
        (os/exit 1))
      (if (not (root?))
        (reexec-as-root cfg "ctl" @["snapshot" "create" snap-label])
        (let [ts (format-timestamp-compact (os/date))
              snap-id (string snap-label "-" ts)]
          (if (and (= fs-name "zfs") (not= zfs-ds ""))
            (let [target (string zfs-ds "@" snap-id)
                  zr (run-capture [(bin-of cfg "zfs" "zfs") "snapshot" target])]
              (if (= (get zr :exit-code) 0)
                (print "[KIKKO SNAPSHOT] Created ZFS root snapshot: " target)
                (do
                  (eprint "kikko-ctl: zfs snapshot failed:\n" (get zr :stderr))
                  (os/exit 1))))
            (let [dest (string "/.snapshots/" snap-id)]
              (when (nil? (file-stat "/.snapshots" true))
                (def mk (run-capture [(bin-of cfg "install" "install") "-d" "-m" "0700" "-o" "root" "-g" "root" "/.snapshots"]))
                (when (not= (get mk :exit-code) 0)
                  (eprint "kikko-ctl: failed to initialize /.snapshots:\n" (get mk :stderr))
                  (os/exit 1)))
              (def res (bch-subvol-snapshot! "/" dest {:mode 8r700 :read-only true :require-root-parent true}))
              (if (get res :ok)
                (print "[KIKKO SNAPSHOT] Created read-only root snapshot: " dest)
                (do
                  (eprint "kikko-ctl: bcachefs snapshot failed: " (get res :error))
                  (os/exit 1))))))))

    "delete"
    (do
      (def snap-name (or (get args 1) ""))
      (when (not (valid-snap-label? snap-name))
        (eprint "Usage: kikko-ctl snapshot delete <snapshot-name>")
        (os/exit 2))
      (when (not root-snaps?)
        (eprint "kikko-ctl: root filesystem '" fs-name "' does not support root CoW snapshots")
        (os/exit 1))
      (if (not (root?))
        (reexec-as-root cfg "ctl" @["snapshot" "delete" snap-name])
        (if (and (= fs-name "zfs") (not= zfs-ds ""))
          (let [target (string zfs-ds "@" snap-name)
                zr (run-capture [(bin-of cfg "zfs" "zfs") "destroy" target])]
            (if (= (get zr :exit-code) 0)
              (print "[KIKKO SNAPSHOT] Destroyed ZFS snapshot: " target)
              (do
                (eprint "kikko-ctl: failed to destroy ZFS snapshot " target ":\n" (get zr :stderr))
                (os/exit 1))))
          (let [target (string "/.snapshots/" snap-name)
                res (bch-subvol-destroy! target {:require-root-parent true})]
            (if (get res :ok)
              (print "[KIKKO SNAPSHOT] Destroyed snapshot: " target)
              (do
                (eprint "kikko-ctl: failed to destroy snapshot " target ": " (get res :error))
                (os/exit 1)))))))

    "rm" (handle-snapshot cfg (array/concat @["delete"] (array/slice args 1)))

    (do
      (print "Usage: kikko-ctl snapshot [list | create [label] | delete <name>]")
      (os/exit 2))))

(defn- wpa-quote
  "Escape `\\` and `\"` and reject ASCII control bytes before passing a quoted token to `wpa_cli`."
  [s]
  (each b s
    (when (or (< b 32) (= b 127))
      (error "SSID/passphrase must not contain ASCII control characters")))
  (string "\""
          (string/replace-all "\"" "\\\"" (string/replace-all "\\" "\\\\" s))
          "\""))

(defn- wpa-ok?
  "Return true iff `wpa_cli` exited `0` and emitted an `OK` status line on stdout."
  [res]
  (and (= (get res :exit-code) 0)
       (truthy?
         (find |(= $ "OK")
               (map string/trim (string/split "\n" (or (get res :stdout) "")))))))

(defn- handle-wifi
  "User-controlled Wi-Fi helper wrapping `wpa_cli` (`/run/wpa_supplicant`)."
  [cfg args]
  (when (or (truthy? (get cfg :airgap false))
            (not (truthy? (get cfg :enableWifi true))))
    (eprint "kikko-ctl wifi: Wi-Fi is disabled on this Host (system.enableWifi = false or system.airgap = true).")
    (os/exit 1))
  (def wpa-cli-bin (bin-of cfg "wpaCli" "/run/current-system/sw/bin/wpa_cli"))
  (def has-sock-access?
    (or (root?)
        (try (truthy? (os/dir "/run/wpa_supplicant")) ([_] false))))
  (def wpa-argv
    (fn [& subargs]
      (if has-sock-access?
        (array/concat @[wpa-cli-bin] subargs)
        (array/concat @[(priv-bin-of cfg) wpa-cli-bin] subargs))))
  (def sub (or (get args 0) "status"))
  (case sub
    "status"
    (os/exit (run-interactive (wpa-argv "status")))

    "scan"
    (do
      (def src (run-interactive (wpa-argv "scan")))
      (when (not= src 0) (os/exit src))
      (os/sleep 1.5)
      (os/exit (run-interactive (wpa-argv "scan_results"))))

    "list"
    (os/exit (run-interactive (wpa-argv "list_networks")))

    "cli"
    (os/exit (run-interactive (wpa-argv)))

    "connect"
    (do
      (def ssid (or (get args 1) ""))
      (when (= ssid "")
        (eprint "Usage: kikko-ctl wifi connect <ssid>")
        (os/exit 2))
      (def quoted-ssid
        (try (wpa-quote ssid)
          ([err]
            (eprint "kikko-ctl wifi: " err)
            (os/exit 2))))
      (def add-res (run-capture (wpa-argv "add_network")))
      (def net-id
        (or (last (filter |(not= $ "") (map string/trim (string/split "\n" (or (get add-res :stdout) "")))))
            ""))
      (when (or (not= (get add-res :exit-code) 0)
                (= net-id "")
                (not (all |(and (>= $ (chr "0")) (<= $ (chr "9"))) net-id)))
        (eprint "kikko-ctl wifi: wpa_cli add_network failed: "
                (string/trim (string (get add-res :stdout) " " (get add-res :stderr))))
        (os/exit 1))

      (prin "WPA2/WPA3 Passphrase (leave empty for open network): ")
      (flush)
      (def raw-line
        (if-let [rsec (sys-fn :read-secret-line)]
          (rsec)
          (do
            (def stty-bin (bin-of cfg "stty" "/run/current-system/sw/bin/stty"))
            (def echo-off?
              (try (= (os/execute [stty-bin "-echo"] :p) 0) ([_] false)))
            (var line nil)
            (defer
              (when echo-off?
                (try (os/execute [stty-bin "echo"] :p) ([_] nil))
                (eprint ""))
              (set line (:read stdin :line)))
            line)))
      (when (nil? raw-line)
        (run-capture (wpa-argv "remove_network" net-id))
        (eprint "kikko-ctl wifi: aborted passphrase input.")
        (os/exit 130))
      (def psk (string/trimr raw-line "\r\n"))
      (when (and (not= psk "") (< (length psk) 8))
        (run-capture (wpa-argv "remove_network" net-id))
        (eprint "kikko-ctl wifi: WPA2/WPA3 passphrase must be at least 8 characters (or empty for open network).")
        (os/exit 2))
      (def quoted-psk
        (if (= psk "")
          nil
          (try (wpa-quote psk)
            ([err]
              (run-capture (wpa-argv "remove_network" net-id))
              (eprint "kikko-ctl wifi: " err)
              (os/exit 2)))))

      # Feed commands to a single `wpa_cli` interactive session via stdin so the plaintext PSK
      # never appears in `/proc/<pid>/cmdline` or `sudo`/`doas` audit logs.
      (def batch-script
        (string "set_network " net-id " ssid " quoted-ssid "\n"
                (if (= psk "")
                  (string "set_network " net-id " key_mgmt NONE\n")
                  (string "set_network " net-id " psk " quoted-psk "\n"))
                "enable_network " net-id "\n"
                "select_network " net-id "\n"
                "save_config\n"
                "quit\n"))
      (def batch-res (run-capture-stdin (wpa-argv) batch-script))
      (def out-lines
        (map (fn [ln]
               (def t (string/trim ln))
               (if (string/has-prefix? "> " t) (string/trim (string/slice t 2)) t))
             (string/split "\n" (or (get batch-res :stdout) ""))))
      (def ok-count (length (filter |(= $ "OK") out-lines)))
      (def has-fail? (truthy? (find |(= $ "FAIL") out-lines)))
      (when (or (not= (get batch-res :exit-code) 0) has-fail? (< ok-count 5))
        (run-capture (wpa-argv "remove_network" net-id))
        (eprint "kikko-ctl wifi: wpa_cli configuration failed (ok=" ok-count ", fail=" has-fail? "): "
                (string/trim (or (get batch-res :stderr) "")))
        (os/exit 1))
      (print "[KIKKO WIFI] Enabled & saved network '" ssid "' (id " net-id ").")
      0)

    (do
      (print "Usage: kikko-ctl wifi [status | scan | list | connect <ssid> | cli]")
      (os/exit 2))))

(defn- handle-subvol
  "Congruent low-level subvolume & checkpoint helper (`BCH_IOCTL_SUBVOLUME_CREATE` / `FICLONE` /
   `BCH_IOCTL_SUBVOLUME_DESTROY`) invoked by Host boot units and admin CLIs."
  [cfg args]
  (def sub (or (get args 0) ""))
  (def backend (ckpt-backend-of cfg))
  (case sub
    "create"
    (do
      (var fallback-mkdir? false)
      (var target "")
      (for i 1 (length args)
        (def a (get args i))
        (if (= a "--fallback-mkdir")
          (set fallback-mkdir? true)
          (set target a)))
      (when (= target "")
        (eprint "Usage: kikko-ctl subvol create [--fallback-mkdir] <abs-path>")
        (os/exit 2))
      (if (not (root?))
        (reexec-as-root cfg "ctl" (array/concat @["subvol"] args))
        (do
          (when (= (get (or (file-stat target true) {}) :type) :directory)
            (break 0))
          (def res (bch-subvol-create! target {:mode 8r755 :backend backend}))
          (if (get res :ok)
            0
            (let [eno (get res :errno 0)]
              # EEXIST (17) when already directory, or ENOTTY (25) / EOPNOTSUPP (95) / EINVAL (22) on non-bcachefs test mounts
              (cond
                (and (= eno 17) (= (get (or (file-stat target true) {}) :type) :directory))
                0

                (and fallback-mkdir? (or (= eno 25) (= eno 95) (= eno 22)))
                (do (os/mkdir target) 0)

                (do
                  (eprint "kikko-ctl subvol create " target ": " (get res :error))
                  (os/exit 1))))))))

    "snapshot"
    (do
      (var ro? false)
      (def pos @[])
      (for i 1 (length args)
        (def a (get args i))
        (if (= a "-r")
          (set ro? true)
          (array/push pos a)))
      (when (not= (length pos) 2)
        (eprint "Usage: kikko-ctl subvol snapshot [-r] <src-path> <dst-path>")
        (os/exit 2))
      (if (not (root?))
        (reexec-as-root cfg "ctl" (array/concat @["subvol"] args))
        (do
          (def res (bch-subvol-snapshot! (get pos 0) (get pos 1) {:read-only ro? :backend backend}))
          (when (not (get res :ok))
            (eprint "kikko-ctl subvol snapshot: " (get res :error))
            (os/exit 1))
          0)))

    "destroy"
    (do
      (def target (or (get args 1) ""))
      (when (= target "")
        (eprint "Usage: kikko-ctl subvol destroy <abs-path>")
        (os/exit 2))
      (if (not (root?))
        (reexec-as-root cfg "ctl" @["subvol" "destroy" target])
        (do
          (def res (bch-subvol-destroy! target {:backend backend}))
          (when (not (get res :ok))
            (eprint "kikko-ctl subvol destroy: " (get res :error))
            (os/exit 1))
          0)))

    (do
      (eprint "Usage: kikko-ctl subvol {create [--fallback-mkdir] <path> | snapshot [-r] <src> <dst> | destroy <path>}")
      (os/exit 2))))

(defn- handle-win-checkpoint
  "Live QMP-quiesced (or cold) `bcachefs` CoW subvolume checkpoint for `kikko-win-vm@<name>.service`."
  [cfg args]
  (def name (or (get args 0) "ux"))
  (def snap-label (or (get args 1) "activated"))
  (when (or (not (valid-snap-label? name)) (not (valid-snap-label? snap-label)))
    (eprint "kikko-win-vm: invalid Windows VM name or checkpoint label")
    (os/exit 2))
  (if (not (root?))
    (reexec-as-root cfg "ctl" @["win-checkpoint" name snap-label])
    (do
      (def conf-path (string "/var/lib/kikko/win-vms/" name ".conf"))
      (def conf-st (file-stat conf-path true))
      (when (or (nil? conf-st) (not= (get conf-st :type) :file) (not= (get conf-st :uid) 0))
        (eprint "kikko-win-vm: '" name "' is not initialized (" conf-path " missing).")
        (os/exit 1))
      (def base-dir (get cfg :vm-base-state-dir "/var/lib/ai-vms"))
      (def run-root (get cfg :run-dir "/run"))
      (def ckpt-root (string base-dir "/.checkpoints"))
      (def src-subvol (string base-dir "/win-" name))
      (def ckpt-leaf (string "win-" name "--" snap-label))
      (def dst-subvol (string ckpt-root "/" ckpt-leaf))
      (def qmp-sock (string run-root "/kikko-win-" name "/qmp.sock"))
      (def unit (string "kikko-win-vm@" name ".service"))
      (def src-st (file-stat src-subvol true))
      (when (or (nil? src-st) (not= (get src-st :type) :directory))
        (eprint "kikko-win-vm: state subvolume not found (or is a symlink): " src-subvol)
        (os/exit 1))
      (when-let [cst (file-stat ckpt-root true)]
        (when (or (not= (get cst :type) :directory) (not= (get cst :uid) 0))
          (eprint "kikko-win-vm: refusing untrusted checkpoint directory: " ckpt-root)
          (os/exit 1)))
      (def iso? (truthy? (get cfg :isolate-vm-uids false)))
      (def ckpt-mode-str (if iso? "0700" "0750"))
      (def ckpt-grp (if iso? "root" "kvm"))
      (def ckpt-mode-oct (if iso? 8r700 8r750))
      (if (nil? (file-stat ckpt-root true))
        (do
          (def mk (run-capture [(bin-of cfg "install" "install") "-d" "-m" ckpt-mode-str "-o" "root" "-g" ckpt-grp ckpt-root]))
          (when (not= (get mk :exit-code) 0)
            (eprint "kikko-win-vm: failed to create " ckpt-root ":\n" (get mk :stderr))
            (os/exit 1)))
        (when iso?
          (run-capture [(bin-of cfg "install" "install") "-d" "-m" "0700" "-o" "root" "-g" "root" ckpt-root])))
      (when (not (nil? (file-stat dst-subvol true)))
        (eprint "kikko-win-vm: checkpoint already exists at " dst-subvol " (pick a new label)")
        (os/exit 1))
      (def st-now (unit-state cfg unit))
      (def backend (ckpt-backend-of cfg))
      (cond
        (= st-now "active")
        (do
          (var sock-ready? (= (get (or (file-stat qmp-sock true) {}) :type) :socket))
          (var tries 0)
          (while (and (not sock-ready?) (< tries 40))
            (ev/sleep 0.05)
            (++ tries)
            (set sock-ready? (= (get (or (file-stat qmp-sock true) {}) :type) :socket)))
          (when (not sock-ready?)
            (eprint "kikko-win-vm: " unit " is active, but QMP socket is unavailable at " qmp-sock)
            (os/exit 1))
          (def res (qmp-live-bch-snapshot! qmp-sock ckpt-root ckpt-leaf src-subvol
                                           {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend}))
          (if (get res :ok)
            (print (string/format "[KIKKO WIN CHECKPOINT] Created live CoW checkpoint (%s, QMP pause %.2f ms): %s"
                                  backend (get res :pause-ms 0) dst-subvol))
            (do
              (eprint "kikko-win-vm: live checkpoint failed"
                      (if (get res :resumed) " (Windows VM resumed cleanly): " " (WARNING: check VM status): ")
                      (get res :error))
              (os/exit 1))))

        (or (= st-now "inactive") (= st-now "failed"))
        (do
          (def res (bch-subvol-snapshot! src-subvol dst-subvol
                                         {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend}))
          (if (get res :ok)
            (print (string "[KIKKO WIN CHECKPOINT] Created cold checkpoint (" backend "): " dst-subvol))
            (do
              (eprint "kikko-win-vm: checkpoint snapshot failed: " (get res :error))
              (os/exit 1))))

        (do
          (eprint "kikko-win-vm: " unit " is currently '" st-now "'; wait for transition to settle before checkpointing")
          (os/exit 1))))))

(defn resolve-app-alias
  "Resolve `firefox` or `app-firefox` against configured `app-aliases`, returning `[:ok alias]` or `[:err msg]`."
  [app-aliases raw]
  (def q (or raw ""))
  (def stripped (if (string/has-prefix? "app-" q) (string/slice q 4) q))
  (if (and (not= stripped "") (find |(= $ stripped) app-aliases))
    [:ok stripped]
    [:err (string "Error: Unknown App VM '" q "'. Configured App VMs: "
                  (if (= (length app-aliases) 0) "(none)" (string/join app-aliases " ")))]))

(defn parse-app-conf-hypervisor
  "Extract whitelisted hypervisor (`qemu-kvm`, `microvm`, `cloud-hypervisor`, `crosvm`)
   from App VM `.jdn` (or legacy `.conf`) text."
  [conf-text]
  (var hv "qemu-kvm")
  (when (string? conf-text)
    (def trimmed (string/trim conf-text))
    (if (string/has-prefix? "{" trimmed)
      (try
        (let [parsed (parse-jdn trimmed)
              v (get parsed :hypervisor "")]
          (when (or (= v "qemu-kvm") (= v "microvm") (= v "cloud-hypervisor") (= v "crosvm"))
            (set hv v)))
        ([_] nil))
      (each raw-line (string/split "\n" conf-text)
        (def line (string/trim raw-line))
        (when (string/has-prefix? "VM_HYPERVISOR=" line)
          (var v (string/trim (string/slice line 14)))
          (when (and (>= (length v) 2)
                     (or (and (string/has-prefix? "'" v) (string/has-suffix? "'" v))
                         (and (string/has-prefix? "\"" v) (string/has-suffix? "\"" v))))
            (set v (string/slice v 1 (- (length v) 1))))
          (when (or (= v "qemu-kvm") (= v "microvm") (= v "cloud-hypervisor") (= v "crosvm"))
            (set hv v))))))
  hv)

(defn- detect-live-app-ctrl-socket
  "Poll `/run/kikko-app-<appKey>` via `AT_SYMLINK_NOFOLLOW` `lstat` (zero untrusted file opens)
   for `qmp.sock`, `ch-api.sock`, or `crosvm.sock`, returning `[hv sock-path]` or `nil`."
  [app-run fallback-hv]
  (def qmp-sock    (string app-run "/qmp.sock"))
  (def ch-sock     (string app-run "/ch-api.sock"))
  (def crosvm-sock (string app-run "/crosvm.sock"))
  (defn probe []
    (def q-ok (= (get (or (file-stat qmp-sock true) {}) :type) :socket))
    (def c-ok (= (get (or (file-stat ch-sock true) {}) :type) :socket))
    (def r-ok (= (get (or (file-stat crosvm-sock true) {}) :type) :socket))
    (cond
      (and (= fallback-hv "cloud-hypervisor") c-ok) ["cloud-hypervisor" ch-sock]
      (and (= fallback-hv "crosvm") r-ok)           ["crosvm" crosvm-sock]
      (and (or (= fallback-hv "qemu-kvm") (= fallback-hv "microvm")) q-ok) [fallback-hv qmp-sock]
      q-ok ["qemu-kvm" qmp-sock]
      c-ok ["cloud-hypervisor" ch-sock]
      r-ok ["crosvm" crosvm-sock]
      nil))
  (var found (probe))
  (var tries 0)
  (while (and (nil? found) (< tries 40))
    (ev/sleep 0.05)
    (++ tries)
    (set found (probe)))
  found)

(defn- handle-app-checkpoint
  "Live hypervisor-quiesced (`qemu-kvm`/`microvm` QMP, `cloud-hypervisor` HTTP/1.1 API, `crosvm` suspend/resume)
   or cold `bcachefs` CoW subvolume checkpoint for `kikko-app-vm@app-<alias>.service`."
  [cfg args]
  (def raw-alias (or (get args 0) ""))
  (when (= raw-alias "")
    (eprint "Usage: kikko-app checkpoint <app-name> [label]")
    (os/exit 2))
  (def [atag alias] (resolve-app-alias (get cfg :app-aliases) raw-alias))
  (when (= atag :err)
    (eprint alias)
    (os/exit 1))
  (def snap-label (or (get args 1) "activated"))
  (when (not (valid-snap-label? snap-label))
    (eprint "kikko-app: invalid checkpoint label '" snap-label "' (start with [A-Za-z0-9] and use [A-Za-z0-9._-]+ without '..' or '/')")
    (os/exit 2))
  (if (not (root?))
    (reexec-as-root cfg "ctl" @["app" "checkpoint" alias snap-label])
    (do
      (def app-key (string "app-" alias))
      (def base-dir (get cfg :vm-base-state-dir "/var/lib/ai-vms"))
      (def run-root (get cfg :run-dir "/run"))
      (def etc-dir  (get cfg :etc-kikko-dir "/etc/kikko"))
      (def ckpt-root (string base-dir "/.checkpoints"))
      (def src-subvol (string base-dir "/" app-key))
      (def ckpt-leaf (string app-key "--" snap-label))
      (def dst-subvol (string ckpt-root "/" ckpt-leaf))
      (def app-run (string run-root "/kikko-app-" app-key))
      (def etc-conf (string etc-dir "/app-vms/" app-key ".jdn"))
      (def unit (string "kikko-app-vm@" app-key ".service"))
      (def src-st (file-stat src-subvol true))
      (when (or (nil? src-st) (not= (get src-st :type) :directory))
        (eprint "kikko-app: App VM state subvolume not found (or is a symlink): " src-subvol)
        (os/exit 1))
      (when-let [cst (file-stat ckpt-root true)]
        (when (or (not= (get cst :type) :directory) (not= (get cst :uid) 0))
          (eprint "kikko-app: refusing untrusted checkpoint directory: " ckpt-root)
          (os/exit 1)))
      (def iso? (truthy? (get cfg :isolate-vm-uids false)))
      (def ckpt-mode-str (if iso? "0700" "0750"))
      (def ckpt-grp (if iso? "root" "kvm"))
      (def ckpt-mode-oct (if iso? 8r700 8r750))
      (if (nil? (file-stat ckpt-root true))
        (do
          (def mk (run-capture [(bin-of cfg "install" "install") "-d" "-m" ckpt-mode-str "-o" "root" "-g" ckpt-grp ckpt-root]))
          (when (not= (get mk :exit-code) 0)
            (eprint "kikko-app: failed to create " ckpt-root ":\n" (get mk :stderr))
            (os/exit 1)))
        (when iso?
          (run-capture [(bin-of cfg "install" "install") "-d" "-m" "0700" "-o" "root" "-g" "root" ckpt-root])))
      (when (not (nil? (file-stat dst-subvol true)))
        (eprint "kikko-app: checkpoint already exists at " dst-subvol " (pick a new label)")
        (os/exit 1))
      (def st-now (unit-state cfg unit))
      (def backend (ckpt-backend-of cfg))
      (cond
        (= st-now "active")
        (do
          (def fallback-hv
            (if-let [rf (sys-fn :read-root-file)]
              (parse-app-conf-hypervisor (rf etc-conf))
              (if (file-exists? etc-conf) (parse-app-conf-hypervisor (slurp etc-conf)) "qemu-kvm")))
          (def live-ctrl (detect-live-app-ctrl-socket app-run fallback-hv))
          (when (nil? live-ctrl)
            (eprint "kikko-app: " unit " is active, but hypervisor control socket is unavailable in " app-run
                    " (restart the App VM once via 'kikko-app restart " alias "' to enable live checkpoints)")
            (os/exit 1))
          (def [hv ctrl-sock] live-ctrl)
          (case hv
            "cloud-hypervisor"
            (do
              (def res (ch-live-bch-snapshot! ctrl-sock ckpt-root ckpt-leaf src-subvol
                                              {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend}))
              (if (get res :ok)
                (print (string/format "[KIKKO APP CHECKPOINT] Created live CoW checkpoint (%s, Cloud Hypervisor pause %.2f ms): %s"
                                      backend (get res :pause-ms 0) dst-subvol))
                (do
                  (eprint "kikko-app: live Cloud Hypervisor checkpoint failed"
                          (if (get res :resumed) " (App VM resumed cleanly): " " (WARNING: check App VM status): ")
                          (get res :error))
                  (os/exit 1))))

            "crosvm"
            (do
              (when (= backend "copy-fallback")
                (eprint "kikko-app: live zero-copy VM checkpoints require bcachefs, XFS (reflink=1), or ZFS (stop App VM first for cold Ext4 checkpoint)")
                (os/exit 1))
              (def crosvm-bin (bin-of cfg "crosvm" "crosvm"))
              (when (not (executable-file? crosvm-bin))
                (eprint "kikko-app: crosvm control binary unavailable for live suspend/resume (" crosvm-bin ")")
                (os/exit 1))
              (def t0 (os/clock :monotonic))
              (def susp (run-capture [crosvm-bin "suspend" ctrl-sock]))
              (when (not= (get susp :exit-code) 0)
                (eprint "kikko-app: crosvm suspend failed before snapshot: " (string/trim (get susp :stderr)))
                (os/exit 1))
              (var res {:ok false :error "interrupted"})
              (var resm {:exit-code 1 :stderr "not resumed"})
              (defer
                (set resm (run-capture [crosvm-bin "resume" ctrl-sock]))
                (set res (bch-subvol-snapshot! src-subvol dst-subvol
                                               {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend})))
              (def pause-ms (max 0 (* 1000 (- (os/clock :monotonic) t0))))
              (def resumed-ok (= (get resm :exit-code) 0))
              (when (not (get res :ok))
                (eprint "kikko-app: live crosvm checkpoint failed"
                        (if resumed-ok " (App VM resumed cleanly): " " (WARNING: crosvm resume also failed): ")
                        (get res :error))
                (os/exit 1))
              (when (not resumed-ok)
                (eprint "kikko-app: snapshot created, but crosvm resume failed: " (string/trim (get resm :stderr)))
                (os/exit 1))
              (print (string/format "[KIKKO APP CHECKPOINT] Created live CoW checkpoint (%s, crosvm pause %.2f ms): %s"
                                    backend pause-ms dst-subvol)))

            (do
              (def res (qmp-live-bch-snapshot! ctrl-sock ckpt-root ckpt-leaf src-subvol
                                               {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend}))
              (if (get res :ok)
                (print (string/format "[KIKKO APP CHECKPOINT] Created live CoW checkpoint (%s, QMP pause %.2f ms): %s"
                                      backend (get res :pause-ms 0) dst-subvol))
                (do
                  (eprint "kikko-app: live QMP checkpoint failed"
                          (if (get res :resumed) " (App VM resumed cleanly): " " (WARNING: check App VM status): ")
                          (get res :error))
                  (os/exit 1))))))

        (or (= st-now "inactive") (= st-now "failed"))
        (do
          (def res (bch-subvol-snapshot! src-subvol dst-subvol
                                         {:mode ckpt-mode-oct :read-only false :require-root-parent true :backend backend}))
          (if (get res :ok)
            (print (string "[KIKKO APP CHECKPOINT] Created cold checkpoint (" backend "): " dst-subvol))
            (do
              (eprint "kikko-app: checkpoint snapshot failed: " (get res :error))
              (os/exit 1))))

        (do
          (eprint "kikko-app: " unit " is currently '" st-now "'; wait for transition to settle before checkpointing")
          (os/exit 1))))))

(defn- handle-app-rollback
  "Crash-safely restore a stopped App VM (`kikko-app-vm@app-<alias>.service`) from a saved checkpoint."
  [cfg args]
  (def raw-alias (or (get args 0) ""))
  (def snap-label (or (get args 1) ""))
  (when (or (= raw-alias "") (not (valid-snap-label? snap-label)))
    (eprint "Usage: kikko-app rollback <app-name> <label>")
    (os/exit 2))
  (def [atag alias] (resolve-app-alias (get cfg :app-aliases) raw-alias))
  (when (= atag :err)
    (eprint alias)
    (os/exit 1))
  (if (not (root?))
    (reexec-as-root cfg "ctl" @["app" "rollback" alias snap-label])
    (do
      (def app-key (string "app-" alias))
      (def base-dir (get cfg :vm-base-state-dir "/var/lib/ai-vms"))
      (def ckpt-root (string base-dir "/.checkpoints"))
      (def ckpt-leaf (string app-key "--" snap-label))
      (def ckpt-path (string ckpt-root "/" ckpt-leaf))
      (def unit (string "kikko-app-vm@" app-key ".service"))
      (def st-now (unit-state cfg unit))
      (when (not (rollback-state-allowed? st-now))
        (eprint "kikko-app: " unit " is currently '" st-now
                "'; stop the App VM first ('kikko-app stop " alias "') before rolling back")
        (os/exit 1))
      (def cst (file-stat ckpt-path true))
      (when (or (nil? cst) (not= (get cst :type) :directory))
        (eprint "kikko-app: checkpoint not found (or is a symlink): " ckpt-path)
        (os/exit 1))
      (def iso? (truthy? (get cfg :isolate-vm-uids false)))
      (def fallback-mode (if iso? 8r700 8r750))
      (def backend (ckpt-backend-of cfg))
      (def res (bch-subvol-rollback! base-dir ckpt-root app-key ckpt-leaf
                                     {:mode fallback-mode :require-root-parent true :backend backend}))
      (if (get res :ok)
        (do
          (print (string "[KIKKO APP ROLLBACK] Restored App VM '" alias "' from checkpoint (" backend "): " ckpt-path))
          (when-let [w (get res :warning)]
            (eprint "kikko-app: warning: " w)))
        (do
          (eprint "kikko-app: failed to roll back App VM '" alias "' from " ckpt-path ": " (get res :error))
          (os/exit 1))))))

(defn- handle-app-checkpoint-rm
  [cfg args]
  (def raw-alias (or (get args 0) ""))
  (def snap-label (or (get args 1) ""))
  (when (or (= raw-alias "") (not (valid-snap-label? snap-label)))
    (eprint "Usage: kikko-app checkpoint-rm <app-name> <label>")
    (os/exit 2))
  (def [atag alias] (resolve-app-alias (get cfg :app-aliases) raw-alias))
  (when (= atag :err)
    (eprint alias)
    (os/exit 1))
  (if (not (root?))
    (reexec-as-root cfg "ctl" @["app" "checkpoint-rm" alias snap-label])
    (do
      (def ckpt-path (string (get cfg :vm-base-state-dir "/var/lib/ai-vms") "/.checkpoints/app-" alias "--" snap-label))
      (def res (bch-subvol-destroy! ckpt-path {:require-root-parent true :backend (ckpt-backend-of cfg)}))
      (if (get res :ok)
        (print "[KIKKO APP CHECKPOINT] Destroyed checkpoint: " ckpt-path)
        (do
          (eprint "kikko-app: failed to destroy checkpoint " ckpt-path ": " (get res :error))
          (os/exit 1))))))

(defn- handle-app-checkpoints
  [cfg args]
  (def raw-alias (or (get args 0) ""))
  (def filter-prefix
    (if (= raw-alias "")
      "app-"
      (let [[atag alias] (resolve-app-alias (get cfg :app-aliases) raw-alias)]
        (when (= atag :err)
          (eprint alias)
          (os/exit 1))
        (string "app-" alias "--"))))
  (if (and (get cfg :isolate-vm-uids false) (not (root?)))
    (reexec-as-root cfg "ctl" (if (= raw-alias "") @["app" "checkpoints"] @["app" "checkpoints" raw-alias]))
    (do
      (def base-dir (get cfg :vm-base-state-dir "/var/lib/ai-vms"))
      (def ckpt-root (string base-dir "/.checkpoints"))
      (if (not (dir-exists? ckpt-root))
        (print "No App VM subvolume checkpoints found in " ckpt-root ".")
        (let [entries (try (os/dir ckpt-root) ([_] nil))]
          (if (nil? entries)
            (if (not (root?))
              (reexec-as-root cfg "ctl" (if (= raw-alias "") @["app" "checkpoints"] @["app" "checkpoints" raw-alias]))
              (do
                (eprint "kikko-app: unable to read " ckpt-root)
                (os/exit 1)))
            (do
              (def snaps
                (filter |(string/has-prefix? filter-prefix $) (sort entries)))
              (if (= (length snaps) 0)
                (print "No App VM subvolume checkpoints found in " ckpt-root ".")
                (each s snaps (print "  " ckpt-root "/" s))))))))))

# =============================================================================
# 3. INTERACTIVE MONOCHROME `fzf` TUI CONTROL CENTER (TAB-DELIMITED)
# =============================================================================

(defn- tui-row
  [action-key category summary]
  (string/format "%s\t%-14s :: %s" action-key category summary))

(defn- build-tui-entries
  [cfg]
  (def rows @[])
  (array/push rows (tui-row "sftp-toggle"   "SFTP Dropbox"   "Toggle strict chrooted SFTP-only airlock (sshd-sftp.service)"))
  (array/push rows (tui-row "sftp-30m"      "SFTP Dropbox"   "Open timed 30m SFTP-only dropbox window (auto-closes)"))
  (array/push rows (tui-row "sftp-1h"       "SFTP Dropbox"   "Open timed 1h SFTP-only dropbox window (auto-closes)"))
  (array/push rows (tui-row "sftp-up"       "SFTP Dropbox"   "Open SFTP-only dropbox until 'kikko-sftp down'"))
  (array/push rows (tui-row "ssh-toggle"    "SSH Airlock"    "Toggle full SSH+SFTP airlock (sshd.service)"))
  (array/push rows (tui-row "ssh-30m"       "SSH Airlock"    "Open timed 30m full SSH+SFTP window (auto-closes)"))
  (array/push rows (tui-row "ssh-1h"        "SSH Airlock"    "Open timed 1h full SSH+SFTP window (auto-closes)"))
  (array/push rows (tui-row "ssh-up"        "SSH Airlock"    "Open full SSH+SFTP airlock until 'kikko-ssh down'"))
  (array/push rows (tui-row "ssh-down"      "Airlock"        "Close active SSH or SFTP airlock immediately"))
  (array/push rows (tui-row "lan-ls-15m"    "LAN Airlock"    "Open timed 15m LocalSend LAN window (53317/tcp+udp)"))
  (array/push rows (tui-row "lan-ls-toggle" "LAN Airlock"    "Toggle LocalSend LAN ports (53317/tcp+udp)"))
  (array/push rows (tui-row "lan-st-30m"    "LAN Airlock"    "Open timed 30m Syncthing LAN window (22000/tcp+udp, 21027/udp)"))
  (array/push rows (tui-row "lan-st-toggle" "LAN Airlock"    "Toggle Syncthing direct LAN ports (22000/tcp+udp, 21027/udp)"))
  (array/push rows (tui-row "lan-down"      "LAN Airlock"    "Close all open LAN app ports (@app_{tcp,udp}_allowed_ports)"))
  (array/push rows (tui-row "tmp-15m"       "/tmp Airlock"   "Open timed 15m /tmp exec window for mise/cpanm/zef (auto-restores noexec)"))
  (array/push rows (tui-row "tmp-toggle"    "/tmp Airlock"   "Toggle Host /tmp between noexec and exec (preserving nodev,nosuid)"))
  (array/push rows (tui-row "tmp-down"      "/tmp Airlock"   "Lock Host /tmp back to nodev,nosuid,noexec immediately"))
  (array/push rows (tui-row "ssh-reload"    "Firewall"       "Reload /etc/nftables.conf (preserving active airlocks)"))
  (array/push rows (tui-row "vm-restart-up" "Sandbox VMs"    "Restart only running Sandbox VMs with staged updates (ACTIVE*)"))
  (each vm (get cfg :vm-ids)
    (array/push rows (tui-row (string "vm-shell:" vm) "Sandbox VM" (string "Attach interactive serial console (" vm ")")))
    (array/push rows (tui-row (string "vm-gui:" vm)   "Sandbox VM" (string "Start waypipe GUI listener (" vm ")")))
    (array/push rows (tui-row (string "vm-start:" vm) "Sandbox VM" (string "Start ai-vm@" vm ".service")))
    (array/push rows (tui-row (string "vm-stop:" vm)  "Sandbox VM" (string "Stop ai-vm@" vm ".service"))))
  (each app (get cfg :app-aliases)
    (array/push rows (tui-row (string "app-run:" app)  "App VM" (string "Launch isolated GUI app (" app ")")))
    (array/push rows (tui-row (string "app-sh:" app)   "App VM" (string "Attach console (" app ")")))
    (array/push rows (tui-row (string "app-stop:" app) "App VM" (string "Stop kikko-app-vm@app-" app ".service"))))
  (array/push rows (tui-row "wifi-cli"      "Network"        "Configure Wi-Fi interactively (wpa_cli)"))
  (when (get-in cfg [:storage :supports-root-snapshots] true)
    (def fs-lbl (if (= (get-in cfg [:storage :filesystem] "bcachefs") "zfs") "ZFS" "bcachefs"))
    (array/push rows (tui-row "snap-create" "Storage"        (string "Create read-only " fs-lbl " root snapshot")))
    (array/push rows (tui-row "snap-list"   "Storage"        (string "List " fs-lbl " root snapshots"))))
  (array/push rows (tui-row "doctor"        "Security Audit" "Run kikko-doctor runtime & flake verification"))
  (array/push rows (tui-row "docs"          "Handbook"       "Browse offline Kikko Markdown handbook (kikko-docs)"))
  (array/push rows (tui-row "quit"          "Exit"           "Close Kikko Control Center"))
  rows)

(defn- pause-tty
  []
  (prin "\nPress Enter to return to Kikko Control Center...")
  (flush)
  (:read stdin :line))

(defn- dispatch-tui-action
  [cfg key]
  (def self-bin (self-ctl-bin cfg))
  (def vmshell-bin (bin-of cfg "vmshell" "vmshell"))
  (def vmgui-bin (bin-of cfg "vmgui" "vmgui"))
  (def app-bin (bin-of cfg "kikkoApp" "kikko-app"))
  (cond
    (= key "quit") :quit
    (= key "sftp-toggle")  (do (run-interactive [self-bin "sftp" "toggle"]) (pause-tty) :continue)
    (= key "sftp-30m")     (do (run-interactive [self-bin "sftp" "window" "30m"]) (pause-tty) :continue)
    (= key "sftp-1h")      (do (run-interactive [self-bin "sftp" "window" "1h"]) (pause-tty) :continue)
    (= key "sftp-up")      (do (run-interactive [self-bin "sftp" "up"]) (pause-tty) :continue)
    (= key "ssh-toggle")   (do (run-interactive [self-bin "ssh" "toggle"]) (pause-tty) :continue)
    (= key "ssh-30m")      (do (run-interactive [self-bin "ssh" "window" "30m"]) (pause-tty) :continue)
    (= key "ssh-1h")       (do (run-interactive [self-bin "ssh" "window" "1h"]) (pause-tty) :continue)
    (= key "ssh-up")       (do (run-interactive [self-bin "ssh" "up"]) (pause-tty) :continue)
    (= key "ssh-down")      (do (run-interactive [self-bin "ssh" "down"]) (pause-tty) :continue)
    (= key "lan-ls-15m")    (do (run-interactive [self-bin "lan" "window" "localsend" "15m"]) (pause-tty) :continue)
    (= key "lan-ls-toggle") (do (run-interactive [self-bin "lan" "toggle" "localsend"]) (pause-tty) :continue)
    (= key "lan-st-30m")    (do (run-interactive [self-bin "lan" "window" "syncthing" "30m"]) (pause-tty) :continue)
    (= key "lan-st-toggle") (do (run-interactive [self-bin "lan" "toggle" "syncthing"]) (pause-tty) :continue)
    (= key "lan-down")      (do (run-interactive [self-bin "lan" "down" "all"]) (pause-tty) :continue)
    (= key "tmp-15m")       (do (run-interactive [self-bin "tmp" "window" "15m"]) (pause-tty) :continue)
    (= key "tmp-toggle")    (do (run-interactive [self-bin "tmp" "toggle"]) (pause-tty) :continue)
    (= key "tmp-down")      (do (run-interactive [self-bin "tmp" "down"]) (pause-tty) :continue)
    (= key "ssh-reload")    (do (run-interactive [self-bin "ssh" "reload"]) (pause-tty) :continue)
    (= key "vm-restart-up")(do (run-interactive [self-bin "--mode=ai-vm-ctl" "restart-updated"]) (pause-tty) :continue)
    (= key "wifi-cli")     (do (run-interactive [self-bin "wifi" "cli"]) :continue)
    (= key "snap-create")  (do (run-interactive [self-bin "snapshot" "create"]) (pause-tty) :continue)
    (= key "snap-list")    (do (run-interactive [self-bin "snapshot" "list"]) (pause-tty) :continue)
    (= key "doctor")
    (let [doc-bin (bin-of cfg "kikkoDoc" "kikko-doctor")
          cmd (if (root?) [doc-bin] [(priv-bin-of cfg) doc-bin])]
      (run-interactive cmd)
      (pause-tty)
      :continue)
    (= key "docs")         (do (run-interactive [(bin-of cfg "kikkoDocs" "kikko-docs")]) :continue)

    (string/has-prefix? "vm-shell:" key)
    (do (run-interactive [vmshell-bin (string/slice key 9) "--auto-start" "-r"]) :continue)

    (string/has-prefix? "vm-gui:" key)
    (do (run-interactive [vmgui-bin (string/slice key 7)]) (pause-tty) :continue)

    (string/has-prefix? "vm-start:" key)
    (do (run-interactive [self-bin "--mode=ai-vm-ctl" "start" (string/slice key 9)]) (pause-tty) :continue)

    (string/has-prefix? "vm-stop:" key)
    (do (run-interactive [self-bin "--mode=ai-vm-ctl" "stop" (string/slice key 8)]) (pause-tty) :continue)

    (string/has-prefix? "app-run:" key)
    (do (run-interactive [app-bin (string/slice key 8)]) (pause-tty) :continue)

    (string/has-prefix? "app-sh:" key)
    (do (run-interactive [app-bin "shell" (string/slice key 7)]) :continue)

    (string/has-prefix? "app-stop:" key)
    (do (run-interactive [app-bin "stop" (string/slice key 9)]) (pause-tty) :continue)

    :continue))

(defn- shell-single-quote
  [s]
  (string "'" (string/replace-all "'" "'\\''" s) "'"))

(defn- run-tui
  [cfg]
  (def preview-cmd (string (shell-single-quote (self-ctl-bin cfg)) " --dashboard"))
  (var keep-running true)
  (while keep-running
    (def entries (string/join (build-tui-entries cfg) "\n"))
    (def fzf-argv
      @[(bin-of cfg "fzf" "fzf")
        "--delimiter=\t"
        "--with-nth=2"
        "--layout=reverse"
        "--border=sharp"
        "--color=bw"
        "--prompt=KIKKO-CTL // "
        "--header=Enter: run | Ctrl-R: refresh | Esc: quit"
        "--preview" preview-cmd
        "--preview-window=right:52%:wrap"
        "--bind=ctrl-r:refresh-preview"])
    (def proc
      (try
        (os/spawn fzf-argv :p {:in :pipe :out :pipe})
        ([_] nil)))
    (if (nil? proc)
      (do
        (render-dashboard cfg)
        (set keep-running false))
      (do
        (:write (get proc :in) entries)
        (:close (get proc :in))
        (def picked (string/trim (or (:read (get proc :out) :all) "")))
        (:close (get proc :out))
        (def code (os/proc-wait proc))
        (if (or (not= code 0) (= picked ""))
          (set keep-running false)
          (do
            (def action-key (first (string/split "\t" picked)))
            (when (= (dispatch-tui-action cfg action-key) :quit)
              (set keep-running false))))))))

(defn- print-ctl-help
  []
  (print ```
Kikko Workstation Control Center (kikko-ctl / kikko-ssh / kikko-sftp / ai-vm-ctl)

Usage:
  kikko-ctl                         Launch interactive monochrome TUI Control Center
  kikko-ctl tui                     Launch interactive monochrome TUI Control Center
  kikko-ctl status                  Print live SSH/SFTP airlock, Guest VM, App VM & snapshot dashboard
  kikko-ctl ssh <cmd> [args...]     Control full SSH+SFTP airlock (sshd.service)
  kikko-ctl sftp <cmd> [args...]    Control strict SFTP-only dropbox airlock (sshd-sftp.service)
  kikko-ctl lan <cmd> [args...]     Control LAN app port airlock (localsend, syncthing, tcp/<port>, udp/<port>)
  kikko-ctl tmp <cmd> [args...]     Control Host /tmp noexec <-> exec airlock (status, window, up, down, toggle)
  kikko-ctl wg <cmd> [addr]         Control WireGuard server routing, nftables includes & dnscrypt-proxy listener (up, down, status)
  kikko-ctl vm <cmd> [vm]           Manage Sandbox Guest VMs (list, status, find, start, stop, restart, checkpoint, rollback, logs, shell, gui)
  kikko-ctl app <cmd> [alias]       Manage isolated App VMs (status, list, launch, shell, stop, restart, checkpoint, rollback)
  kikko-ctl wifi [cmd]              Manage Host Wi-Fi via wpa_supplicant (status, scan, list, connect <ssid>, cli)
  kikko-ctl snapshot [list|create]  List or create read-only CoW root snapshots (bcachefs / ZFS)
  kikko-ctl doctor [--quick|--json] Run kikko-doctor security & alignment audit
  kikko-ctl docs [--html]           Browse offline Kikko documentation

Fast Full SSH+SFTP Airlock Alias (sshd.service -> /etc/ssh/sshd_config):
  kikko-ssh up [--ttl 30m]          Start sshd.service & open @ssh_allowed_ports
  kikko-ssh window [30m]            Open full SSH+SFTP airlock for a bounded time window (default: 30m)
  kikko-ssh down                    Close airlock port in @ssh_allowed_ports & stop sshd/sshd-sftp
  kikko-ssh toggle                  Toggle full SSH+SFTP airlock (or switch from sftp-only to full SSH+SFTP)
  kikko-ssh status                  Show sshd/sshd-sftp posture, nftables, and chrooted SFTP dropbox state

Fast Strict SFTP-Only Dropbox Alias (sshd-sftp.service -> /etc/ssh/sshd_config_sftp):
  kikko-sftp up [--ttl 30m]         Start sshd-sftp.service (AllowUsers sftp only; PermitTTY no)
  kikko-sftp window [30m]           Open strict SFTP-only dropbox for a bounded time window (default: 30m)
  kikko-sftp down                   Close airlock port in @ssh_allowed_ports & stop sshd/sshd-sftp
  kikko-sftp toggle                 Toggle strict SFTP-only dropbox (or downgrade from full SSH to SFTP-only)
  kikko-sftp status                 Show sshd/sshd-sftp posture, nftables, and chrooted SFTP dropbox state

Fast LAN App Port Airlock Alias (@app_tcp_allowed_ports & @app_udp_allowed_ports):
  kikko-lan window [localsend|syncthing] [15m]  Open timed LAN port window (kernel auto-expiry; default: localsend 15m)
  kikko-lan up <localsend|syncthing|port/<port>>  Open LAN ports until 'kikko-lan down' (supports --ttl 15m)
  kikko-lan down [localsend|syncthing|all]      Close specific LAN profile or flush all open LAN app ports
  kikko-lan toggle [localsend|syncthing]        Toggle LAN app profile open/closed
  kikko-lan status                              Inspect live @app_{tcp,udp}_allowed_ports & remaining TTLs

Fast Host /tmp Exec Airlock Alias (MS_REMOUNT|MS_BIND preserving nodev,nosuid):
  kikko-tmp window [15m]                        Temporarily allow exec on /tmp (for mise/cpanm/zef; auto-restores noexec)
  kikko-tmp up [--ttl 15m]                      Remount /tmp nodev,nosuid,exec
  kikko-tmp down                                Restore /tmp nodev,nosuid,noexec immediately
  kikko-tmp toggle                              Toggle /tmp between noexec and exec
  kikko-tmp status                              Show live /tmp VFS mount flags & expiry timer state
```))

(defn- handle-ctl
  [cfg args]
  (when (= (length args) 0)
    (if (and (os/isatty stdin) (os/isatty stdout))
      (run-tui cfg)
      (render-dashboard cfg))
    (break 0))

  (def sub (get args 0))
  (def rest (array/slice args 1))
  (case sub
    "--dashboard" (render-dashboard cfg)
    "tui"         (run-tui cfg)
    "status"      (render-dashboard cfg)
    "ssh"         (handle-airlock cfg "ssh" rest)
    "sftp"        (handle-airlock cfg "sftp" rest)
    "lan"         (handle-lan cfg rest)
    "tmp"         (handle-tmp cfg rest)
    "wg"          (handle-wg cfg rest)
    "wifi"        (handle-wifi cfg rest)
    "snapshot"    (handle-snapshot cfg rest)
    "subvol"      (handle-subvol cfg rest)
    "win-checkpoint" (handle-win-checkpoint cfg rest)
    "resolve-vm"  (handle-resolve-vm cfg rest)
    "doctor"      (os/exit (run-interactive (array/concat @[(bin-of cfg "kikkoDoc" "kikko-doctor")] rest)))
    "docs"        (os/exit (run-interactive (array/concat @[(bin-of cfg "kikkoDocs" "kikko-docs")] rest)))

    "vm"
    (do
      (def vsub (or (get rest 0) "list"))
      (def raw-vm (or (get rest 1) ""))
      (case vsub
        "list"            (handle-ai-vm-ctl cfg @["list"])
        "restart-updated" (handle-ai-vm-ctl cfg @["restart-updated"])
        "reload-updated"  (handle-ai-vm-ctl cfg @["restart-updated"])
        "status"          (if (= raw-vm "")
                            (handle-ai-vm-ctl cfg @["list"])
                            (handle-ai-vm-ctl cfg @["status" raw-vm]))
        "logs"            (handle-ai-vm-ctl cfg @["logs" raw-vm])
        "start"           (handle-ai-vm-ctl cfg @["start" raw-vm])
        "stop"            (handle-ai-vm-ctl cfg @["stop" raw-vm])
        "restart"         (handle-ai-vm-ctl cfg @["restart" raw-vm])
        "checkpoint"      (handle-ai-vm-ctl cfg (array/concat @["checkpoint"] (array/slice rest 1)))
        "rollback"        (handle-ai-vm-ctl cfg (array/concat @["rollback"] (array/slice rest 1)))
        "checkpoint-rm"   (handle-ai-vm-ctl cfg (array/concat @["checkpoint-rm"] (array/slice rest 1)))
        "checkpoints"     (handle-ai-vm-ctl cfg @["checkpoints" raw-vm])
        "find"            (let [vf (bin-of cfg "vmfind" "vmfind")]
                            (os/exit (run-interactive (if (= raw-vm "") [vf] [vf raw-vm]))))
        "shell"           (do
                            (def id (resolve-vm-or-exit cfg raw-vm))
                            (os/exit (run-interactive [(bin-of cfg "vmshell" "vmshell") id "--auto-start" "-r"])))
        "gui"             (do
                            (def id (resolve-vm-or-exit cfg raw-vm))
                            (os/exit (run-interactive [(bin-of cfg "vmgui" "vmgui") id])))
        (do (eprint "Usage: kikko-ctl vm [list|status|find|shell|gui|start|stop|restart|checkpoint|rollback|checkpoint-rm|checkpoints|restart-updated|logs] [<vm>]") (os/exit 2))))

    "app"
    (do
      (def asub (or (get rest 0) "status"))
      (def alias (get rest 1))
      (def app-bin (bin-of cfg "kikkoApp" "kikko-app"))
      (case asub
        "status"          (if alias (os/exit (run-interactive [app-bin "status" alias]))
                                    (os/exit (run-interactive [app-bin "list"])))
        "list"            (os/exit (run-interactive [app-bin "list"]))
        "launch"          (if alias (os/exit (run-interactive [app-bin alias]))
                                    (do (eprint "Usage: kikko-ctl app launch <alias>") (os/exit 2)))
        "shell"           (if alias (os/exit (run-interactive [app-bin "shell" alias]))
                                    (do (eprint "Usage: kikko-ctl app shell <alias>") (os/exit 2)))
        "stop"            (if alias (os/exit (run-interactive [app-bin "stop" alias]))
                                    (do (eprint "Usage: kikko-ctl app stop <alias>") (os/exit 2)))
        "restart"         (if alias (os/exit (run-interactive [app-bin "restart" alias]))
                                    (do (eprint "Usage: kikko-ctl app restart <alias>") (os/exit 2)))
        "restart-updated" (os/exit (run-interactive [app-bin "restart-updated"]))
        "reload-updated"  (os/exit (run-interactive [app-bin "restart-updated"]))
        "checkpoint"      (handle-app-checkpoint cfg (array/slice rest 1))
        "rollback"        (handle-app-rollback cfg (array/slice rest 1))
        "checkpoint-rm"   (handle-app-checkpoint-rm cfg (array/slice rest 1))
        "checkpoints"     (handle-app-checkpoints cfg (array/slice rest 1))
        (do (eprint "Usage: kikko-ctl app [status|list|launch|shell|stop|restart|restart-updated|checkpoint|rollback|checkpoint-rm|checkpoints] [<alias>]") (os/exit 2))))

    "-h"     (print-ctl-help)
    "--help" (print-ctl-help)
    "help"   (print-ctl-help)
    (do
      (eprint "kikko-ctl: unknown command '" sub "'")
      (print-ctl-help)
      (os/exit 2))))

# =============================================================================
# 4. BUILT-IN SELF-TEST SUITE (`janet resources/bin/kikko-ctl.janet --self-test`)
# =============================================================================

(defn self-test
  []
  (assert (valid-duration? "30m") "30m must be valid duration")
  (assert (valid-duration? "2h") "2h must be valid duration")
  (assert (not (valid-duration? "0m")) "0m must be rejected")
  (assert (not (valid-duration? "30m;rm")) "shell injection duration must be rejected")

  (assert (valid-snap-label? "pre-upgrade_01") "valid snap label rejected")
  (assert (not (valid-snap-label? "-leading-dash")) "leading-dash snap label must be rejected")
  (assert (not (valid-snap-label? "../etc")) "dot-dot snap label must be rejected")
  (assert (not (valid-snap-label? "a/b")) "slash snap label must be rejected")

  # Rollback safety predicate: only fully stopped units (`inactive` / `failed`) may be rolled back
  (assert (rollback-state-allowed? "inactive") "inactive unit must allow rollback")
  (assert (rollback-state-allowed? "failed") "failed unit must allow rollback")
  (assert (not (rollback-state-allowed? "active")) "active unit must block rollback")
  (assert (not (rollback-state-allowed? "activating")) "activating unit must block rollback")
  (assert (not (rollback-state-allowed? "deactivating")) "deactivating unit must block rollback")
  (assert (not (rollback-state-allowed? "reloading")) "reloading unit must block rollback")
  (assert (not (rollback-state-allowed? "unknown")) "unknown/failed-systemctl state must block rollback")

  # Timestamp & `dirfd`-anchored `bcachefs` path splitter checks
  (assert (= (format-timestamp-compact {:year 2026 :month 0 :month-day 0 :hours 5 :minutes 9 :seconds 3})
             "20260101-050903")
          "0-indexed Janet os/date timestamp formatting failed")
  (assert (= (split-parent-and-leaf "/var/lib/ai-vms/.checkpoints/ux--activated")
             ["/var/lib/ai-vms/.checkpoints" "ux--activated"])
          "split-parent-and-leaf nested path failed")
  (assert (= (split-parent-and-leaf "/.snapshots")
             ["/" ".snapshots"])
          "split-parent-and-leaf root child failed")
  (assert (nil? (split-parent-and-leaf "/")) "root / must be rejected as subvolume leaf")
  (assert (nil? (split-parent-and-leaf "/var/lib/ai-vms/")) "trailing slash must be rejected")
  (assert (nil? (split-parent-and-leaf "relative/path")) "relative path must be rejected")
  (assert (nil? (split-parent-and-leaf "/var/lib/..")) "dot-dot leaf must be rejected")

  (def fleet ["sandbox.alpha" "sandbox.bravo" "systems" "windows-dev"])
  (def active @{"sandbox.bravo" true})

  # --nth lookup & bounds check
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" active "" "1" false nil)
             [:ok "sandbox.alpha"]) "--nth 1 failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" active "" "4" false nil)
             [:ok "windows-dev"]) "--nth 4 failed")
  (assert (= (first (resolve-vm-id-pure fleet "sandbox.alpha" active "" "5" false nil))
             :err) "--nth out-of-bounds must fail")

  # Empty query: single active VM auto-selected, non-TTY fallback, single-VM shortcut
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" active "" "" false nil)
             [:ok "sandbox.bravo"]) "single active VM auto-select failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" @{} "" "" false nil)
             [:ok "sandbox.alpha"]) "defaultVmId fallback failed")
  (assert (= (resolve-vm-id-pure ["vm1"] "vm1" @{} "" "" false nil)
             [:ok "vm1"]) "single-VM shortcut failed")

  # Exact, namespace, leaf, prefix, and dotted-segment prefix resolution
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" active "systems" "" false nil)
             [:ok "systems"]) "exact match failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" active "sandbox" "" false nil)
             [:ok "sandbox.bravo"]) "namespace active member preference failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" @{} "sandbox" "" false nil)
             [:ok "sandbox.alpha"]) "namespace first member fallback failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" @{} "bravo" "" false nil)
             [:ok "sandbox.bravo"]) "leaf shorthand failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" @{} ".alpha" "" false nil)
             [:ok "sandbox.alpha"]) ".leaf shorthand failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" @{} "win" "" false nil)
             [:ok "windows-dev"]) "prefix shorthand failed")
  (assert (= (resolve-vm-id-pure fleet "sandbox.alpha" @{} "s.b" "" false nil)
             [:ok "sandbox.bravo"]) "dotted-segment prefix s.b failed")
  (assert (= (first (resolve-vm-id-pure fleet "sandbox.alpha" @{} "s" "" false nil))
             :err) "ambiguous prefix 's' must error")
  (assert (= (first (resolve-vm-id-pure fleet "sandbox.alpha" @{} "nonexistent" "" false nil))
             :err) "unknown VM must error")

  # Strict `/etc/kikko/ctl.jdn` parser & schema validator (positive & negative cases)
  (def sample-ctl-jdn
    ```
    {
      :schemaVersion 1
      :hostName "kikko"
      :privCmd "sudo"
      :sshPort 22
      :disableIpv6 true
      :targetDisk "/dev/nvme0n1"
      :luksRootSectorSize 4096
      :devWorkspacesDir "/home/dev/workspaces"
      :sftpUploadDir "/var/lib/sftp/upload"
      :etcKikkoDir "/etc/kikko"
      :runDir "/run"
      :defaultVmId "sandbox.alpha"
      :vmRangeLabel "sandbox.alpha|windows-dev"
      :vms [
        {:id "sandbox.alpha" :name "sandbox" :description "Primary AI sandbox" :profileKey "prof-a"}
        {:id "windows-dev" :name "windows-dev" :description "Cross/Wine VM" :profileKey "prof-b"}
      ]
      :appAliases ["firefox"]
      :bins {:systemctl "/nix/store/mock/bin/systemctl"}
    }
    ```)
  (def parsed-sample (parse-jdn sample-ctl-jdn))
  (def [vtag vcfg] (validate-ctl-config parsed-sample))
  (assert (= vtag :ok) (string "valid ctl.jdn rejected: " vcfg))
  (assert (= (get vcfg :vm-ids) ["sandbox.alpha" "windows-dev"]) "ctl.jdn vm-ids normalization failed")
  (assert (= (get-in vcfg [:bins "systemctl"]) "/nix/store/mock/bin/systemctl") "ctl.jdn :bins normalization failed")
  (assert (= (ckpt-backend-of vcfg) "bcachefs-subvol") "default ctl.jdn :storage checkpoint-backend failed")
  (def [xtag xcfg]
    (validate-ctl-config
      (merge parsed-sample
             @{:storage {:filesystem "xfs"
                         :checkpointBackend "ficlone-reflink"
                         :supportsRootSnapshots false
                         :zfsRootDataset ""}})))
  (assert (and (= xtag :ok)
               (= (ckpt-backend-of xcfg) "ficlone-reflink")
               (= (get-in xcfg [:storage :supports-root-snapshots]) false))
          "ctl.jdn :storage xfs/ficlone-reflink normalization failed")
  (assert (= (first (validate-ctl-config @{:schemaVersion 99})) :err) "bad schemaVersion must fail")
  (assert (= (first (validate-ctl-config (merge parsed-sample @{:privCmd "/tmp/evil"}))) :err)
          "untrusted privCmd must fail")
  # Verify `parse-jdn` strictly rejects symbols, code forms, trailing forms, and truncated JDN
  (each bad-jdn ["" "# only comment\n" "{:a 1" "{:a}" "{:a 1} {:b 2}" "(os/exit 1)" "{:a evil-sym}" "{:a 'quoted}"]
    (assert (= (try (do (parse-jdn bad-jdn) :accepted) ([_] :rejected)) :rejected)
            (string "parse-jdn failed to reject invalid/non-inert JDN: " bad-jdn)))

  # Duration-to-milliseconds, systemd transition states & `NETLINK_NETFILTER` set status formatting
  (assert (= (duration-to-ms "90s") 90000) "duration-to-ms 90s failed")
  (assert (= (duration-to-ms "30m") 1800000) "duration-to-ms 30m failed")
  (assert (= (duration-to-ms "2h") 7200000) "duration-to-ms 2h failed")
  (assert (= (duration-to-ms "1d") 86400000) "duration-to-ms 1d failed")
  (assert (= (duration-to-ms "365d") 31536000000) "duration-to-ms 365d upper bound failed")
  (assert (= (duration-to-ms "300") 300000) "duration-to-ms bare seconds failed")
  (assert (nil? (duration-to-ms "0m")) "duration-to-ms 0m must be nil")
  (assert (nil? (duration-to-ms "366d")) "duration-to-ms >365d must be nil")
  (assert (not (valid-duration? "999999999999999999d")) "overflow duration must be rejected")

  (assert (unit-active-or-starting? "active") "active must count as up")
  (assert (unit-active-or-starting? "activating") "activating (ExecStartPost) must count as up")
  (assert (unit-active-or-starting? "reloading") "reloading (ExecReload) must count as up")
  (assert (not (unit-active-or-starting? "deactivating")) "deactivating (ExecStopPost) must not count as up")
  (assert (not (unit-active-or-starting? "inactive")) "inactive must not count as up")

  (assert (= (get (format-nft-set-status {:ok true :open false} 22) :open) false)
          "empty Netlink set must report closed")
  (assert (= (format-nft-set-status {:ok true :open true} 22)
             {:open true :expires-ms nil :detail "open (port 22)"})
          "unbounded Netlink set formatting failed")
  (assert (= (format-nft-set-status {:ok true :open true :expires-ms 1794000} 22)
             {:open true :expires-ms 1794000 :detail "open (port 22, expires 29m54s)"})
          "timed Netlink set formatting failed")

  # Pure Janet `NETLINK_NETFILTER` `nf_tables` set codec & adversarial framing checks
  (def req-dump (nft-encode-getsetelem "filter" "ssh_allowed_ports" 42))
  (assert (= (length req-dump) 56) "GETSETELEM wire length must be 56 bytes")
  (assert (nil? (nft-encode-getsetelem "" "ssh_allowed_ports" 1)) "empty table must be rejected")
  (assert (nil? (nft-encode-getsetelem "filter\0evil" "ssh_allowed_ports" 1)) "embedded NUL must be rejected")
  (assert (nil? (nft-encode-getsetelem (string/repeat "a" 256) "ssh_allowed_ports" 1)) "256B table must be rejected")

  (def batch-open (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 22 1800000))
  (assert (= (length batch-open) 184) "BATCH(BEGIN + DEL + NEW(port+timeout) + END) must be 184 bytes")
  (def batch-max (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 22 31536000000))
  (assert (= (length batch-max) 184) "365d max timeout batch encoding failed")
  (def batch-flush (nft-encode-set-batch "filter" "ssh_allowed_ports" true false 0 nil))
  (assert (= (length batch-flush) 96) "BATCH(BEGIN + DEL + END) must be 96 bytes")

  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" false false 22 nil)) "noop batch must fail")
  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 0 1000)) "port 0 must fail")
  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 70000 1000)) "port >65535 must fail")
  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 22 0)) "0ms non-nil ttl must fail")
  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 22 0.5)) "fractional ttl must fail")
  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 22 math/nan)) "NaN ttl must fail")
  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 22 math/inf)) "+Inf ttl must fail")
  (assert (nil? (nft-encode-set-batch "filter" "ssh_allowed_ports" true true 22 31536000001)) ">365d ttl must fail")

  # Construct synthetic kernel reply frames (including high-bit portid `0x80001234` and `NLA_F_NET_BYTEORDER` on EXPIRATION)
  (def hi-portid 0x80001234)
  (defn mk-reply-nlmsg [mtype mflags mseq mpid body]
    (def b @"")
    (def pad (- (nla-align (length body)) (length body)))
    (push-u32-he b (+ 16 (nla-align (length body))))
    (push-u16-he b mtype)
    (push-u16-he b mflags)
    (push-u32-he b mseq)
    (push-u32-he b mpid)
    (buffer/push-string b body)
    (repeat pad (buffer/push-byte b 0))
    (string b))
  (defn mk-i32-body [neg-or-zero]
    (def b @"")
    (push-u32-he b (if (< neg-or-zero 0) (+ 4294967296 neg-or-zero) neg-or-zero))
    (repeat 16 (buffer/push-byte b 0)) # embedded offending nlmsghdr stub
    (string b))

  # Batch ACK (0) vs -ENOENT (-2), positive non-zero error, INT32_MIN, & short nlmsgerr (<20B)
  (def ack-frame (mk-reply-nlmsg nlmsg-error 0 3 hi-portid (mk-i32-body 0)))
  (def enoent-frame (mk-reply-nlmsg nlmsg-error 0 2 hi-portid (mk-i32-body -2)))
  (def pos-err-frame (mk-reply-nlmsg nlmsg-error 0 2 hi-portid (mk-i32-body 5)))
  (def imin-err-frame (mk-reply-nlmsg nlmsg-error 0 2 hi-portid (mk-i32-body -2147483648)))
  (def short-err-frame (mk-reply-nlmsg nlmsg-error 0 2 hi-portid "\x00\x00\x00\x00"))
  (assert (= (nft-decode-batch-reply [ack-frame] hi-portid) {:ok true}) "batch ACK decode failed")
  (def err-dec (nft-decode-batch-reply [enoent-frame] hi-portid))
  (assert (and (= (get err-dec :ok) false) (= (get err-dec :errno) 2)) "batch -ENOENT decode failed")
  (assert (= (get (nft-decode-batch-reply [pos-err-frame] hi-portid) :ok) false) "positive NLMSG_ERROR must fail")
  (assert (= (get (nft-decode-batch-reply [imin-err-frame] hi-portid) :ok) false) "INT32_MIN NLMSG_ERROR must fail")
  (assert (= (get (nft-decode-batch-reply [short-err-frame] hi-portid) :ok) false) "<20B NLMSG_ERROR must fail")
  (assert (= (get (nft-decode-batch-reply [] hi-portid) :ok) false) "empty batch reply must fail")

  # Set dump with 3 elements (ports 2222, interval-end sentinel at 9022, and 22 + EXPIRATION = 1794000ms) + NLMSG_DONE
  (defn mk-dump-elem [p exp-ms &opt iv-end?]
    (def kv @"") (push-u16-be kv p)
    (def kn @"") (push-nlattr kn nfta-data-value kv)
    (def el @"") (push-nlattr-nested el nfta-set-elem-key kn)
    (when iv-end?
      (push-nlattr el nfta-set-elem-flags (string "\x00\x00\x00" (string/from-bytes nft-set-elem-interval-end))))
    (when exp-ms
      (def ev @"") (push-u64-be ev exp-ms)
      (push-nlattr el (+ nla-f-net-byteorder nfta-set-elem-expiration) ev))
    el)
  (def el-list @"")
  (push-nlattr-nested el-list nfta-list-elem (mk-dump-elem 2222 nil))
  (push-nlattr-nested el-list nfta-list-elem (mk-dump-elem 9022 nil true))
  (push-nlattr-nested el-list nfta-list-elem (mk-dump-elem 22 1794000))
  (def dump-body (buffer/new 64))
  (buffer/push-byte dump-body nfproto-inet 0 0 0) # struct nfgenmsg
  (push-nlattr-strz dump-body nfta-set-elem-list-table "filter")
  (push-nlattr-strz dump-body nfta-set-elem-list-set "ssh_allowed_ports")
  (push-nlattr-nested dump-body nfta-set-elem-list-elems el-list)
  (def dump-msg (mk-reply-nlmsg nft-msg-newsetelem 0x0002 7 hi-portid dump-body))
  (def done-body @"") (push-u32-he done-body 0)
  (def done-msg (mk-reply-nlmsg nlmsg-done 0x0002 7 hi-portid done-body))

  (assert (= (nft-decode-set-dump [dump-msg done-msg] hi-portid 7 22)
             {:ok true :open true :expires-ms 1794000})
          "multi-element kernel set dump decode failed")
  (assert (= (nft-decode-set-dump [dump-msg done-msg] hi-portid 7 2222)
             {:ok true :open true :expires-ms nil})
          "unbounded element decode failed")
  (assert (= (nft-decode-set-dump [dump-msg done-msg] hi-portid 7 9022)
             {:ok true :open false :expires-ms nil})
          "interval-end sentinel element must not count as open")
  (assert (= (nft-decode-set-dump [dump-msg done-msg] hi-portid 7 8022)
             {:ok true :open false :expires-ms nil})
          "absent port in non-empty set must report closed")
  (assert (= (nft-decode-set-dump [done-msg] hi-portid 7 22)
             {:ok true :open false :expires-ms nil})
          "empty set dump (NLMSG_DONE only) failed")

  # Adversarial / malformed Netlink frames must fail closed without throwing
  (def zero-nlmsg (do (def b @"") (push-u32-he b 0) (repeat 12 (buffer/push-byte b 0)) (string b)))
  (def oob-nlmsg  (do (def b @"") (push-u32-he b 9999) (repeat 12 (buffer/push-byte b 0)) (string b)))
  (def zero-nla   (do (def b @"") (buffer/push-byte b nfproto-inet 0 0 0)
                      (push-u16-he b 0) (push-u16-he b 1)
                      (mk-reply-nlmsg nft-msg-newsetelem 0 7 hi-portid b)))
  (def oob-nla    (do (def b @"") (buffer/push-byte b nfproto-inet 0 0 0)
                      (push-u16-he b 500) (push-u16-he b 1)
                      (mk-reply-nlmsg nft-msg-newsetelem 0 7 hi-portid b)))
  (each bad-frames [["\x01\x02\x03"]
                    [zero-nlmsg]
                    [oob-nlmsg]
                    [zero-nla done-msg]
                    [oob-nla done-msg]
                    [imin-err-frame]
                    [pos-err-frame]
                    [ack-frame]
                    [short-err-frame]
                    [dump-msg] # missing NLMSG_DONE
                    [(mk-reply-nlmsg nlmsg-done 0 7 0x11111111 done-body)]] # wrong portid
    (assert (= (get (nft-decode-set-dump bad-frames hi-portid 7 22) :ok) false)
            "malformed Netlink dump frame was not rejected"))
  (assert (= (get (nft-decode-set-dump [done-msg] hi-portid 99 22) :ok) false)
          "mismatched Netlink sequence was not rejected")

  # Multi-set `kikko-lan` profile resolution & atomic batch encoding checks
  (assert (= (resolve-lan-spec "localsend") {:label "localsend" :tcp [53317] :udp [53317]})
          "localsend LAN spec failed")
  (assert (= (resolve-lan-spec "syncthing") {:label "syncthing" :tcp [22000] :udp [22000 21027]})
          "syncthing LAN spec failed")
  (assert (= (resolve-lan-spec "tcp/8080") {:label "tcp/8080" :tcp [8080] :udp []})
          "tcp/8080 LAN spec failed")
  (assert (= (resolve-lan-spec "udp/5353") {:label "udp/5353" :tcp [] :udp [5353]})
          "udp/5353 LAN spec failed")
  (assert (= (resolve-lan-spec "port/9090") {:label "tcp+udp/9090" :tcp [9090] :udp [9090]})
          "port/9090 LAN spec failed")
  (assert (nil? (resolve-lan-spec "900")) "bare integer 900 must remain a duration, not a port")
  (assert (nil? (resolve-lan-spec "tcp/70000")) "out-of-range LAN port must fail")
  (assert (nil? (resolve-lan-spec "evil;cmd")) "invalid LAN profile must fail")
  (def multi-batch
    (nft-encode-elems-batch "filter"
      @[{:set "app_tcp_allowed_ports" :op :add :ports [53317] :ttl-ms 900000}
        {:set "app_udp_allowed_ports" :op :add :ports [53317] :ttl-ms 900000}]))
  (assert (and (string? multi-batch) (> (length multi-batch) 200)) "multi-set LAN batch encoding failed")
  (def all-dec (nft-decode-set-dump-all [dump-msg done-msg] hi-portid 7))
  (assert (and (get all-dec :ok) (= (length (get all-dec :elems)) 2))
          "nft-decode-set-dump-all must exclude interval-end sentinels")

  # App VM alias resolver & `.jdn`/legacy `.conf` hypervisor enum parser checks
  (assert (= (resolve-app-alias ["firefox" "localsend"] "firefox") [:ok "firefox"]) "app alias exact match failed")
  (assert (= (resolve-app-alias ["firefox" "localsend"] "app-localsend") [:ok "localsend"]) "app- prefix alias match failed")
  (assert (= (first (resolve-app-alias ["firefox"] "unknown")) :err) "unknown app alias must error")
  (assert (= (parse-app-conf-hypervisor "{\n  :hypervisor \"crosvm\"\n}\n") "crosvm")
          "JDN crosvm parse failed")
  (assert (= (parse-app-conf-hypervisor "{:hypervisor \"cloud-hypervisor\"}") "cloud-hypervisor")
          "JDN cloud-hypervisor parse failed")
  (assert (= (parse-app-conf-hypervisor "{:hypervisor \"evil;cmd\"}") "qemu-kvm")
          "JDN non-whitelisted hypervisor must default safely")
  (assert (= (parse-app-conf-hypervisor "APP_KEY='app-firefox'\nVM_HYPERVISOR='cloud-hypervisor'\n") "cloud-hypervisor")
          "quoted cloud-hypervisor parse failed")
  (assert (= (parse-app-conf-hypervisor "VM_HYPERVISOR=crosvm\n") "crosvm") "unquoted crosvm parse failed")
  (assert (= (parse-app-conf-hypervisor "VM_HYPERVISOR=evil;cmd\n") "qemu-kvm") "non-whitelisted hypervisor must default safely")

  # Tab-delimited TUI entries must never use ambiguous `|` slicing
  (def rows (build-tui-entries vcfg))
  (assert (all |(truthy? (string/find "\t" $)) rows) "every TUI row must be tab-delimited")
  (assert (= (first (string/split "\t" (first rows))) "sftp-toggle") "tab-delimited TUI key extraction failed")

  # `/proc/mounts` fallback mount-flag parser checks (`kikko-tmp`)
  (def sample-mounts
    "tmpfs /tmp tmpfs rw,nosuid,nodev,noexec,relatime,size=8192000k,mode=1777 0 0\nbcachefs /home bcachefs rw,nosuid,nodev,noatime 0 0\n")
  (assert (= (parse-proc-mount-flags sample-mounts "/tmp")
             {:readonly false :nosuid true :nodev true :noexec true})
          "parse-proc-mount-flags /tmp noexec failed")
  (assert (= (parse-proc-mount-flags sample-mounts "/home")
             {:readonly false :nosuid true :nodev true :noexec false})
          "parse-proc-mount-flags /home exec failed")

  # `/run/kikko/airlock-state.jdn` monotonic TTL persistence & `nft-sync sync` planner checks
  (def sample-airlock
    {:ssh {:open true :expires-mono-ms 900000}
     :lan-tcp @{8080 600000 9090 :unbounded 7000 100000}
     :lan-udp @{5353 300000}})
  (def encoded-airlock (encode-airlock-state-jdn sample-airlock))
  (def decoded-airlock (parse-jdn encoded-airlock))
  (assert (= (get decoded-airlock :schemaVersion) 2) "airlock-state.jdn schemaVersion round-trip failed")
  (assert (= (get-in decoded-airlock [:ssh :expires-mono-ms]) 900000) "airlock-state.jdn ssh mono deadline round-trip failed")
  (assert (= (get-in decoded-airlock [:lan-tcp 9090]) :unbounded) "airlock-state.jdn :unbounded round-trip failed")
  (def plan-active (compute-airlock-restore-plan decoded-airlock 200000 true true))
  (assert (= (get plan-active :ssh) {:open true :ttl-ms 700000 :expired false})
          "compute-airlock-restore-plan must preserve remaining monotonic SSH TTL")
  (assert (= (get-in plan-active [:lan-tcp 8080]) 400000) "LAN TCP remaining monotonic TTL failed")
  (assert (= (get-in plan-active [:lan-tcp 9090]) :unbounded) "LAN TCP unbounded preserve failed")
  (assert (nil? (get-in plan-active [:lan-tcp 7000])) "expired LAN TCP entry must be dropped")
  (assert (= (get-in plan-active [:lan-tcp 53317]) :unbounded) "localsend auto-open TCP 53317 failed")
  (assert (= (get-in plan-active [:lan-udp 5353]) 100000) "LAN UDP remaining monotonic TTL failed")
  (assert (= (get-in plan-active [:lan-udp 53317]) :unbounded) "localsend auto-open UDP 53317 failed")
  (def plan-expired (compute-airlock-restore-plan decoded-airlock 1000000 true false))
  (assert (= (get plan-expired :ssh) {:open false :ttl-ms nil :expired true})
          "expired timed SSH window must never be promoted to permanent on nft reload")
  (assert (= (plan-nft-sync-ssh-op (get plan-expired :ssh) true) :flush)
          "expired SSH window must flush static sshAutoStart element on reload")
  (assert (= (plan-nft-sync-ssh-op (get plan-active :ssh) true) [:replace 700000])
          "timed SSH window must replace static sshAutoStart permanent element with remaining TTL")
  (def plan-no-state (compute-airlock-restore-plan nil 200000 true false))
  (assert (= (get plan-no-state :ssh) {:open true :ttl-ms nil :expired false})
          "manual sshd without state file must still restore unbounded")
  (assert (= (plan-nft-sync-ssh-op (get plan-no-state :ssh) false) :open)
          "unbounded sshd must open when closed")
  (assert (= (plan-nft-sync-ssh-op {:open false :ttl-ms nil :expired false} true) :flush)
          "stopped sshd must flush static sshAutoStart element on reload")

  # WireGuard listen address validator & dnscrypt-proxy TOML PEG rewriter checks
  (assert (valid-wg-dns-addr? "10.192.122.1:53") "valid IPv4:port WG DNS address rejected")
  (assert (valid-wg-dns-addr? "[fd00::1]:5353") "valid [IPv6]:port WG DNS address rejected")
  (assert (not (valid-wg-dns-addr? "10.192.122.256:53")) "octet >255 must be rejected")
  (assert (not (valid-wg-dns-addr? "10.192.122.1:0")) "port 0 must be rejected")
  (assert (not (valid-wg-dns-addr? "10.192.122.1:70000")) "port >65535 must be rejected")
  (assert (not (valid-wg-dns-addr? "10.192.122.1:53;rm")) "shell injection must be rejected")
  (def sample-toml
    (string "# listen_addresses = ['9.9.9.9:53']\n"
            "custom_listen_addresses = ['8.8.8.8:53']\n"
            "note = \"\"\"\nlisten_addresses = ['7.7.7.7:53']\n\"\"\"\n"
            "listen_addresses = ['127.0.0.1:53']\n"
            "ipv4_servers = true\n"))
  (def rw-once (rewrite-dnscrypt-listen-addrs sample-toml "10.192.122.1:53"))
  (assert (not (nil? (string/find `custom_listen_addresses = ['8.8.8.8:53']` rw-once)))
          "dnscrypt TOML rewriter must not match key suffix custom_listen_addresses")
  (assert (not (nil? (string/find `listen_addresses = ['7.7.7.7:53']` rw-once)))
          "dnscrypt TOML rewriter must not rewrite inside multiline TOML string")
  (assert (not (nil? (string/find `listen_addresses = ["127.0.0.1:53", "10.192.122.1:53"]` rw-once)))
          "dnscrypt TOML rewriter failed to append WG address while skipping commented/string lines")
  (assert (= (rewrite-dnscrypt-listen-addrs rw-once "10.192.122.1:53") rw-once)
          "dnscrypt TOML rewriter must be idempotent")
  (assert (string/has-prefix? `listen_addresses = ["127.0.0.1:53", "10.192.122.1:53"]`
                              (rewrite-dnscrypt-listen-addrs "ipv4_servers = true\n" "10.192.122.1:53"))
          "dnscrypt TOML rewriter fallback prepend must preserve 127.0.0.1:53")

  (print "kikko-ctl self-test ok")
  0)

(defn main
  [& raw-args]
  (when (= (get raw-args 1) "--self-test")
    (break (self-test)))

  (var mode "ctl")
  (def argv0 (or (get raw-args 0) "kikko-ctl"))
  (cond
    (string/has-suffix? "kikko-ssh" argv0)            (set mode "ssh")
    (string/has-suffix? "kikko-sftp" argv0)           (set mode "sftp")
    (string/has-suffix? "kikko-lan" argv0)            (set mode "lan")
    (string/has-suffix? "kikko-tmp" argv0)            (set mode "tmp")
    (string/has-suffix? "kikko-wg-server-up" argv0)   (set mode "wg-up")
    (string/has-suffix? "kikko-wg-server-down" argv0) (set mode "wg-down")
    (string/has-suffix? "ai-vm-ctl" argv0)            (set mode "ai-vm-ctl"))

  (def allow-mode-override?
    (or (= mode "ctl")
        (string/has-suffix? "kikko-ctl" argv0)
        (string/has-suffix? "kikko-sys-cli" argv0)))

  (var ctl-jdn-path default-ctl-jdn-path)
  (def clean-args @[])
  (for i 1 (length raw-args)
    (def a (get raw-args i))
    (cond
      (and allow-mode-override? (string/has-prefix? "--mode=" a))
      (set mode (string/slice a 7))

      (string/has-prefix? "--ctl-jdn=" a)
      (set ctl-jdn-path (string/slice a 10))

      (array/push clean-args a)))

  # Allow `-h` / `--help` on any multicall entrypoint even when `/etc/kikko/ctl.jdn` is absent
  (when (and (= (length clean-args) 1)
             (let [a0 (get clean-args 0)]
               (or (= a0 "-h") (= a0 "--help") (= a0 "help"))))
    (case mode
      "ssh"       (print "Usage: kikko-ssh [status | up [--ttl 30m] | window [30m] | down | toggle | reload]")
      "sftp"      (print "Usage: kikko-sftp [status | up [--ttl 30m] | window [30m] | down | toggle | reload]")
      "lan"       (print "Usage: kikko-lan [status | window [localsend|syncthing|tcp/<port>|udp/<port>|port/<port>] [15m] | up <target> [--ttl 15m] | down [target|all] | toggle [target]]")
      "tmp"       (print "Usage: kikko-tmp [status | window [15m] | up [--ttl 15m] | exec | down | noexec | toggle]")
      "wg"        (print "Usage: kikko-ctl wg [status | up [10.192.122.1:53] | down]")
      "wg-up"     (print "Usage: kikko-wg-server-up [10.192.122.1:53]")
      "wg-down"   (print "Usage: kikko-wg-server-down")
      "ai-vm-ctl" (print "Usage: ai-vm-ctl {start|stop|restart|status|logs|checkpoint|rollback|checkpoint-rm} [<vm>|all] [label] | ai-vm-ctl {list|checkpoints|restart-updated}")
      (print-ctl-help))
    (break 0))

  (def cfg (load-ctl-jdn ctl-jdn-path))
  (set active-nft-family (get cfg :nft-family nfproto-inet))
  (case mode
    "ssh"        (handle-airlock cfg "ssh" clean-args)
    "sftp"       (handle-airlock cfg "sftp" clean-args)
    "lan"        (handle-lan cfg clean-args)
    "tmp"        (handle-tmp cfg clean-args)
    "wg"         (handle-wg cfg clean-args)
    "wg-up"      (handle-wg cfg (array/concat @["up"] clean-args))
    "wg-down"    (handle-wg cfg @["down"])
    "nft-sync"   (handle-nft-sync cfg clean-args)
    "ai-vm-ctl"  (handle-ai-vm-ctl cfg clean-args)
    "resolve-vm" (handle-resolve-vm cfg clean-args)
    (handle-ctl cfg clean-args)))
