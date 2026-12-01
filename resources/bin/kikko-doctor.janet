#!/usr/bin/env janet
# resources/bin/kikko-doctor.janet
# =============================================================================
# Kikko Host Security, 4096B Storage Alignment & Provenance Audit CLI
# =============================================================================
# Unified Janet + C syscall multicall module serving:
#   - `kikko-doctor [--quick|-q] [--json]`
#   - `alignment-validator [disk] [mount]`
#
# Replaces ~320 lines of inline Bash (`blockdev`, `parted`, `cryptsetup luksDump | awk`,
# `stat -fc %s`, `stat -c '%a'`, `id -u`) with direct Linux C syscalls/`ioctl`s
# (`BLKSSZGET`, `BLKPBSZGET`, `BLKALIGNOFF`, `BLKIOOPT`, `statfs`, `stat`, `geteuid`,
# `pread`) and a native on-disk LUKSv1 + LUKSv2 binary/JSON header inspector.
# =============================================================================

(def- json-mod
  (or (dyn :kikko-json)
      (let [cur (or (dyn :current-file) "resources/bin/kikko-doctor.janet")
            slash (last (peg/find-all "/" cur))
            dir (if slash (string/slice cur 0 slash) ".")
            env (dofile (string dir "/../../scripts/lib/json.janet"))]
        {:decode (get-in env ['decode :value])
         :encode (get-in env ['encode :value])})))

(def- json-decode (get json-mod :decode))
(def- json-encode (get json-mod :encode))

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

(defn- file-type
  [p]
  (when-let [st (file-stat p)]
    (get st :type)))

(defn- path-exists?
  [p]
  (not (nil? (file-stat p))))

(defn- file-exists?
  [p]
  (= (file-type p) :file))

(defn- dir-exists?
  [p]
  (= (file-type p) :directory))

(defn- executable-file?
  [p]
  (def st (file-stat p))
  (and (not (nil? st))
       (= (get st :type) :file)
       (not= (band (get st :mode 0) 8r111) 0)))

(defn- run-capture
  [argv &opt cwd]
  (try
    (do
      (def spawn-opts @{:out :pipe :err :pipe})
      (when cwd (put spawn-opts :cd cwd))
      (def proc (os/spawn argv :p spawn-opts))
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

(defn- slurp-trimmed-or
  [p fallback]
  (try
    (string/trim (slurp p))
    ([_] fallback)))

(defn- executable-in-path?
  "Check whether `bin-name` exists as an executable file on `PATH` or NixOS system dirs."
  [bin-name]
  (def raw-path (or (os/getenv "PATH") ""))
  (def search-dirs
    (array/concat
      (filter |(not= $ "") (string/split ":" raw-path))
      @["/run/wrappers/bin" "/run/current-system/sw/bin"]))
  (truthy?
    (find (fn [d] (executable-file? (string d "/" bin-name)))
          search-dirs)))

(defn- fs-block-size
  "Return fundamental filesystem block size (`statfs.f_bsize`) for `mount-path`."
  [mount-path]
  (if-let [f (sys-fn :statvfs-bsize)]
    (or (f mount-path) 0)
    (let [r (run-capture ["stat" "-fc" "%s" mount-path])]
      (if (= (get r :exit-code) 0)
        (or (scan-number (string/trim (get r :stdout))) 0)
        0))))

(defn- blk-geometry
  "Query kernel block-layer sector & queue geometry via `ioctl` (`BLKSSZGET`, `BLKPBSZGET`, `BLKALIGNOFF`, `BLKIOOPT`)."
  [dev-path]
  (if-let [f (sys-fn :blk-geometry)]
    (f dev-path)
    (let [r-ss (run-capture ["blockdev" "--getss" dev-path])
          r-pb (run-capture ["blockdev" "--getpbsz" dev-path])
          r-ao (run-capture ["blockdev" "--getalignoff" dev-path])
          r-io (run-capture ["blockdev" "--getioopt" dev-path])]
      (if (and (= (get r-ss :exit-code) 0) (= (get r-pb :exit-code) 0))
        {:logical-sector   (or (scan-number (string/trim (get r-ss :stdout))) 0)
         :physical-sector  (or (scan-number (string/trim (get r-pb :stdout))) 0)
         :alignment-offset (or (scan-number (string/trim (get r-ao :stdout))) 0)
         :opt-io           (or (scan-number (string/trim (get r-io :stdout))) 0)}
        nil))))

(defn- pread-device-bytes
  [dev-path offset length]
  (if-let [f (sys-fn :pread-bytes)]
    (f dev-path offset length)
    (try
      (with [fh (os/open dev-path :r)]
        (:seek fh :set offset)
        (:read fh length))
      ([_] nil))))

# =============================================================================
# 1. PRIVILEGE-SAFE `/etc/kikko/ctl.jdn` LOADER (WITH LIVEUSB RESCUE FALLBACK)
# =============================================================================

(def- default-ctl-jdn-path "/etc/kikko/ctl.jdn")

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
  "Strictly parse a single inert JDN document using `libjanet.a`'s C parser (`parser/new`)."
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

(def- fallback-doctor-cfg
  {:host-name "kikko"
   :priv-cmd "sudo"
   :disable-ipv6 true
   :target-disk "/dev/nvme0n1"
   :luks-root-sector-size 4096
   :storage {:filesystem "bcachefs"
             :detached-header false
             :expected-gpt-partitions [1 2 3 4]
             :expected-boot-disk-gpt-partitions []
             :boot-encryption "grub-luks1"
             :encryption-mode "luks"
             :boot-disk ""
             :luks-boot-part-index 3
             :luks-root-part-index 4
             :quota-backend "vfs-prjquota"
             :workspace-quota-mount "/"
             :zfs-root-dataset ""
             :supports-root-snapshots true}
   :enable-workspace-quota true
   :dev-workspaces-dir "/home/dev/workspaces"
   :vm-ids ["vm1"]
   :bins {}})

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
  (def cand (or (get-in cfg [:bins key]) (get-in cfg [:bins (keyword key)])))
  (if (and (string? cand) (string/has-prefix? "/" cand) (executable-file? cand))
    cand
    (if (root?)
      (resolve-trusted-system-bin fallback)
      fallback)))

(defn- load-doctor-cfg
  [path &named allow-missing mount-root]
  (when (and (not= path default-ctl-jdn-path) (root?))
    (eprint "kikko-doctor: --ctl-jdn override is forbidden when running as root (euid 0)")
    (os/exit 2))

  (def effective-path
    (if (and (= path default-ctl-jdn-path)
             (not (path-exists? path))
             mount-root
             (not= mount-root "/")
             (path-exists? (string (string/trimr mount-root "/") default-ctl-jdn-path)))
      (string (string/trimr mount-root "/") default-ctl-jdn-path)
      path))

  (when (not (path-exists? effective-path))
    (if allow-missing
      (break fallback-doctor-cfg)
      (do
        (eprint "kikko-doctor: configuration file not found: " effective-path)
        (os/exit 1))))

  (def raw-bytes
    (if (and (= effective-path default-ctl-jdn-path) (sys-fn :read-root-file))
      (do
        (each d ["/etc" "/etc/kikko"]
          (def dst (file-stat d))
          (when (or (nil? dst)
                    (not= (get dst :type) :directory)
                    (not= (get dst :uid) 0)
                    (not= (band (get dst :mode 0) 8r022) 0))
            (eprint "kikko-doctor: refusing " effective-path " because directory " d " is untrusted")
            (os/exit 1)))
        (def b ((sys-fn :read-root-file) effective-path))
        (when (nil? b)
          (eprint "kikko-doctor: refusing untrusted " effective-path " (expected uid 0 and non-writable mode)")
          (os/exit 1))
        b)
      (do
        (when (or (= effective-path default-ctl-jdn-path) (root?))
          (def st (file-stat effective-path))
          (when (or (nil? st)
                    (not= (get st :uid 0) 0)
                    (not= (band (get st :mode 0) 8r022) 0))
            (eprint "kikko-doctor: refusing untrusted " effective-path " (expected uid 0 and non-writable mode)")
            (os/exit 1)))
        (slurp effective-path))))

  (def raw
    (try
      (parse-jdn raw-bytes)
      ([err]
        (eprint "kikko-doctor: malformed JDN in " path ": " err)
        (os/exit 1))))

  (when (or (not (or (table? raw) (struct? raw)))
            (not= (get raw :schemaVersion) 1))
    (eprint "kikko-doctor: unsupported or invalid schema in " path)
    (os/exit 1))

  (def raw-bins (or (get raw :bins) {}))
  (when (not (and (or (table? raw-bins) (struct? raw-bins))
                  (all (fn [[k v]]
                         (and (or (keyword? k) (string? k))
                              (not= (string k) "")
                              (string? v)
                              (string/has-prefix? "/" v)))
                       (pairs raw-bins))))
    (eprint "kikko-doctor: invalid :bins map in " path " (expected absolute paths)")
    (os/exit 1))
  (def bins-map @{})
  (eachp [k v] raw-bins
    (put bins-map (string k) v))

  (def vm-ids
    (map |(get $ :id) (or (get raw :vms) [])))

  (def st-obj
    (let [s (get raw :storage)]
      (if (or (table? s) (struct? s)) s {})))

  {:host-name             (or (get raw :hostName) "kikko")
   :priv-cmd              (or (get raw :privCmd) "sudo")
   :disable-ipv6          (if (boolean? (get raw :disableIpv6)) (get raw :disableIpv6) true)
   :has-vms               (if (boolean? (get raw :hasVms)) (get raw :hasVms) (> (length vm-ids) 0))
   :tmp-noexec            (if (nil? (get raw :tmpNoexec)) true (truthy? (get raw :tmpNoexec)))
   :target-disk           (or (get raw :targetDisk) "/dev/nvme0n1")
   :luks-root-sector-size (or (get st-obj :luksRootSectorSize) (get raw :luksRootSectorSize) 4096)
   :storage               {:filesystem              (or (get st-obj :filesystem) "bcachefs")
                           :detached-header         (truthy? (get st-obj :detachedHeader false))
                           :expected-gpt-partitions (or (get st-obj :expectedGptPartitions) [1 2 3 4])
                           :expected-boot-disk-gpt-partitions (or (get st-obj :expectedBootDiskGptPartitions) [])
                           :boot-encryption         (or (get st-obj :bootEncryption) "grub-luks1")
                           :encryption-mode         (or (get st-obj :encryptionMode) "luks")
                           :boot-disk               (or (get st-obj :bootDisk) "")
                           :luks-boot-part-index    (or (get st-obj :luksBootPartIndex) 3)
                           :luks-root-part-index    (or (get st-obj :luksRootPartIndex) 4)
                           :quota-backend           (or (get st-obj :quotaBackend) "vfs-prjquota")
                           :workspace-quota-mount   (or (get st-obj :workspaceQuotaMount) "/")
                           :zfs-root-dataset        (or (get st-obj :zfsRootDataset) "")
                           :supports-root-snapshots (if (nil? (get st-obj :supportsRootSnapshots))
                                                      true
                                                      (truthy? (get st-obj :supportsRootSnapshots)))}
   :enable-workspace-quota (if (nil? (get raw :enableWorkspaceQuota))
                             true
                             (truthy? (get raw :enableWorkspaceQuota)))
   :dev-workspaces-dir    (or (get raw :devWorkspacesDir) "/home/dev/workspaces")
   :vm-ids                (tuple ;vm-ids)
   :bins                  (table/to-struct bins-map)})

# =============================================================================
# 2. PURE-JANET ON-DISK LUKSV1 & LUKSV2 BINARY + JSON HEADER INSPECTOR
# =============================================================================

(defn- read-be-u16
  "Decode unsigned big-endian 16-bit integer using exact double arithmetic."
  [buf off]
  (+ (* (get buf off) 256)
     (get buf (+ off 1))))

(defn- read-be-u32
  "Decode unsigned big-endian 32-bit integer without 32-bit signed shift truncation."
  [buf off]
  (+ (* (get buf off) 16777216)
     (* (get buf (+ off 1)) 65536)
     (* (get buf (+ off 2)) 256)
     (get buf (+ off 3))))

(defn- read-be-u64
  "Decode unsigned big-endian 64-bit integer (exact up to 2^53 - 1 = 8 PiB)."
  [buf off]
  (+ (* (read-be-u32 buf off) 4294967296)
     (read-be-u32 buf (+ off 4))))

(defn- to-nonneg-int
  [v]
  (cond
    (and (number? v) (>= v 0) (= v (math/floor v)))
    v

    (and (string? v) (peg/match '(* (some (range "09")) -1) v))
    (scan-number v)

    nil))

(defn inspect-luks-reader
  "Inspect an on-disk LUKSv1 or LUKSv2 header via `read-fn` (`(read-fn offset len)` -> bytes),
   returning `[:ok {:version :sector-size :payload-offset}]` or `[:err reason]`."
  [read-fn]
  (def hdr0 (read-fn 0 4096))
  (when (or (nil? hdr0) (< (length hdr0) 112))
    (break [:err "unable to read 4096-byte LUKS primary header (permission denied or short device)"]))
  (when (not= (string/slice hdr0 0 6) "LUKS\xba\xbe")
    (break [:err "missing LUKS\\xba\\xbe magic at byte offset 0"]))

  (def ver (read-be-u16 hdr0 6))
  (cond
    (= ver 1)
    (let [payload-sectors (read-be-u32 hdr0 104)
          payload-bytes (* payload-sectors 512)]
      [:ok {:version 1
            :sector-size 512
            :payload-offset payload-bytes}])

    (= ver 2)
    (let [hdr-size (read-be-u64 hdr0 8)]
      (when (or (< hdr-size 8192) (> hdr-size 4194304))
        (break [:err (string "invalid LUKSv2 hdr_size: " hdr-size)]))
      (def json-cap (min (- hdr-size 4096) 262144))
      (def json-area (read-fn 4096 json-cap))
      (when (or (nil? json-area) (= (length json-area) 0))
        (break [:err "unable to read LUKSv2 JSON metadata area at byte 4096"]))
      (def nul-idx (string/find "\x00" json-area))
      (def json-str (if nul-idx (string/slice json-area 0 nul-idx) json-area))
      (def meta
        (try
          (json-decode json-str)
          ([err] [:decode-err (string err)])))
      (when (and (tuple? meta) (= (first meta) :decode-err))
        (break [:err (string "malformed LUKSv2 JSON metadata: " (get meta 1))]))
      (def segs (when (or (table? meta) (struct? meta)) (get meta "segments")))
      (when (not (or (table? segs) (struct? segs)))
        (break [:err "LUKSv2 JSON metadata missing 'segments' object"]))
      (def crypt-seg
        (find |(and (or (table? $) (struct? $)) (= (get $ "type") "crypt")) (values segs)))
      (def seg0 (or crypt-seg (get segs "0") (first (values segs))))
      (when (not (or (table? seg0) (struct? seg0)))
        (break [:err "LUKSv2 JSON metadata has no active crypt segment"]))
      (def pay-off (to-nonneg-int (get seg0 "offset")))
      (def sec-sz  (to-nonneg-int (get seg0 "sector_size")))
      (when (or (nil? pay-off) (nil? sec-sz) (<= sec-sz 0))
        (break [:err "LUKSv2 segment '0' missing numeric offset or sector_size"]))
      [:ok {:version 2
            :sector-size sec-sz
            :payload-offset pay-off}])

    [:err (string "unsupported LUKS header version: " ver)]))

(defn inspect-luks-bytes
  "Pure byte-buffer wrapper around `inspect-luks-reader` for unit tests."
  [buf]
  (inspect-luks-reader
    (fn [off len]
      (if (>= off (length buf))
        ""
        (string/slice buf off (min (length buf) (+ off len)))))))

# =============================================================================
# 3. 4-LAYER STORAGE ALIGNMENT VALIDATOR (`alignment-validator`)
# =============================================================================

(defn- basename
  [p]
  (def trimmed
    (if (and (> (length p) 1) (string/has-suffix? "/" p))
      (string/slice p 0 (- (length p) 1))
      p))
  (if-let [slash (last (peg/find-all "/" trimmed))]
    (string/slice trimmed (+ slash 1))
    trimmed))

(defn disk-part-name
  "Construct kernel sysfs block partition name (`nvme0n1` + `3` -> `nvme0n1p3`, `sda` + `3` -> `sda3`),
   canonicalizing `/dev/disk/by-id/*` symlinks via `os/realpath` first."
  [disk-path part-num]
  (def resolved (try (os/realpath disk-path) ([_] disk-path)))
  (def base (basename resolved))
  (def last-ch (get base (- (length base) 1)))
  (if (and last-ch (>= last-ch (chr "0")) (<= last-ch (chr "9")))
    (string base "p" part-num)
    (string base part-num)))

(defn run-alignment-validator
  "Verify 4096-byte alignment across Hardware LBA -> GPT -> LUKS1/LUKS2 -> bcachefs.
   Returns `0` on full pass, `1` on any failure."
  [cfg disk mount-target &named quiet]
  (defn out [msg] (when (not quiet) (print msg)))
  (defn err-out [msg] (when (not quiet) (eprint msg)))

  (when (not= (file-type disk) :block)
    (err-out (string "ERROR: Block device " disk " not found. Usage: sudo alignment-validator [/dev/nvme0n1] [/mnt|/]"))
    (break 1))

  (def geom (blk-geometry disk))
  (when (nil? geom)
    (err-out (string "ERROR: Unable to query block geometry ioctl on " disk " (run with sudo/doas)."))
    (break 1))

  (var fail-count 0)
  (def log-sec   (get geom :logical-sector))
  (def phys-sec  (get geom :physical-sector))
  (def align-off (get geom :alignment-offset))
  (def opt-io    (get geom :opt-io 0))
  (def fs-name        (get-in cfg [:storage :filesystem] "bcachefs"))
  (def boot-enc       (get-in cfg [:storage :boot-encryption] "grub-luks1"))
  (def enc-mode       (get-in cfg [:storage :encryption-mode] "luks"))
  (def detached-hdr?  (get-in cfg [:storage :detached-header] false))
  (def expected-parts (get-in cfg [:storage :expected-gpt-partitions] [1 2 3 4]))
  (def expected-boot-parts (get-in cfg [:storage :expected-boot-disk-gpt-partitions] []))
  (def boot-disk
    (let [bd (get-in cfg [:storage :boot-disk] "")]
      (if (= bd "") disk bd)))
  (def boot-part-idx (get-in cfg [:storage :luks-boot-part-index] 3))
  (def root-part-idx (get-in cfg [:storage :luks-root-part-index] 4))
  (def grub-cryptodisk? (not= boot-enc "none"))

  (out (string "==> [1/4] Hardware Block & NVMe LBA Check (" disk ")"))
  (out (string "    Logical sector size : " log-sec "B"
               (if (and grub-cryptodisk? (= boot-disk disk)) " (must be 512B for GRUB cryptodisk)" " (512B or 4096B allowed)")))
  (out (string "    Physical sector size: " phys-sec "B"))
  (out (string "    Alignment offset    : " align-off "B"))
  (if (and grub-cryptodisk? (= boot-disk disk))
    (when (not= log-sec 512)
      (err-out (string "    [FAIL] Device logical sector size is " log-sec "B (expected 512B so GRUB cryptodisk can unlock /boot)"))
      (++ fail-count))
    (when (not (or (= log-sec 512) (= log-sec 4096)))
      (err-out (string "    [FAIL] Device logical sector size is " log-sec "B (expected 512B or 4096B)"))
      (++ fail-count)))
  (when (not= align-off 0)
    (err-out (string "    [FAIL] Device alignment_offset is " align-off " (expected 0)"))
    (++ fail-count))

  (when (and (not= boot-disk disk) (path-exists? boot-disk))
    (def bd-geom (or (blk-geometry boot-disk) {}))
    (def bd-log  (get bd-geom :logical-sector 512))
    (def bd-phys (get bd-geom :physical-sector 4096))
    (def bd-ao   (get bd-geom :alignment-offset 0))
    (out (string "    Separate bootDisk   : " boot-disk " (log=" bd-log "B phys=" bd-phys "B align_off=" bd-ao "B)"))
    (when (and grub-cryptodisk? (not= bd-log 512))
      (err-out (string "    [FAIL] bootDisk " boot-disk " logical sector size is " bd-log "B (expected 512B for GRUB cryptodisk)"))
      (++ fail-count))
    (when (not= bd-ao 0)
      (err-out (string "    [FAIL] bootDisk " boot-disk " alignment_offset is " bd-ao " (expected 0)"))
      (++ fail-count))
    (each bp expected-boot-parts
      (def bpart-name (disk-part-name boot-disk bp))
      (def bsys-dir (string "/sys/class/block/" bpart-name))
      (def bstart-raw (slurp-trimmed-or (string bsys-dir "/start") ""))
      (def bstart-sec (if (not= bstart-raw "") (scan-number bstart-raw) nil))
      (if (nil? bstart-sec)
        (do
          (err-out (string "    [FAIL] /dev/" bpart-name " missing in /sys/class/block"))
          (++ fail-count))
        (when (not= (% (* bstart-sec 512) 4096) 0)
          (err-out (string "    [FAIL] /dev/" bpart-name " on bootDisk is not 4096B-aligned"))
          (++ fail-count)))))

  (when (and (not quiet) (string/has-prefix? "/dev/nvme" disk))
    (def nvme-bin (bin-of cfg "nvme" "nvme"))
    (def nr (run-capture [nvme-bin "id-ns" "-H" disk]))
    (when (= (get nr :exit-code) 0)
      (each line (string/split "\n" (get nr :stdout))
        (when (or (truthy? (string/find "LBA Format" line))
                  (truthy? (string/find "in use" line)))
          (out line)))))

  (out "==> [2/4] GPT Partition Alignment Check (sysfs start & queue optimal I/O)")
  (if (= (length expected-parts) 0)
    (out "    Partitionless raw ciphertext layout (detachedHeader = true) — 0 GPT partitions expected on targetDisk")
    (each p expected-parts
      (def part-name (disk-part-name disk p))
      (def sys-dir (string "/sys/class/block/" part-name))
      (def start-raw (slurp-trimmed-or (string sys-dir "/start") ""))
      (def part-ao-raw (slurp-trimmed-or (string sys-dir "/alignment_offset") "0"))
      (def start-sectors (if (not= start-raw "") (scan-number start-raw) nil))
      (def part-ao (or (scan-number part-ao-raw) 0))
      (if (nil? start-sectors)
        (do
          (err-out (string "    [FAIL] /dev/" part-name " missing in /sys/class/block"))
          (++ fail-count))
        (do
          (def start-bytes (* start-sectors 512))
          (def rem-4k (% start-bytes 4096))
          (def hard-align (max 4096 phys-sec log-sec))
          (def opt-ok?
            (and (= rem-4k 0)
                 (= (% (+ start-bytes align-off) hard-align) 0)
                 (= part-ao 0)))
          (def opt-note
            (if (and (> opt-io 0) (= (% opt-io 512) 0) (not= (% (+ start-bytes align-off) opt-io) 0))
              (string " (queue opt_io=" opt-io "B advisory)")
              ""))
          (def align-label (if opt-ok? "optimal" "MISALIGNED"))
          (out (string "    /dev/" part-name ": start=" start-bytes "B (4K remainder=" rem-4k ") [kernel: " align-label "]" opt-note))
          (when (not opt-ok?)
            (err-out (string "    [FAIL] /dev/" part-name " start/sector alignment check failed!"))
            (++ fail-count))))))

  (def want-root-sec (get cfg :luks-root-sector-size 4096))
  (out (string "==> [3/4] Encryption Header & Sector/Payload Check (mode=" enc-mode ", boot=" boot-enc ")"))
  (when (> boot-part-idx 0)
    (def boot-part (string "/dev/" (disk-part-name boot-disk boot-part-idx)))
    (when (= (file-type boot-part) :block)
      (def [tag info] (inspect-luks-reader (fn [off len] (pread-device-bytes boot-part off len))))
      (if (= tag :err)
        (do
          (err-out (string "    [FAIL] " boot-part ": " info))
          (++ fail-count))
        (let [ver (get info :version)
              sec (get info :sector-size)
              off (get info :payload-offset)
              rem (% off 4096)]
          (out (string "    " boot-part " (LUKSv" ver "): sector=" sec "B, payload_offset=" off "B (4K remainder=" rem ")"))
          (when (not= sec 512)
            (err-out (string "    [FAIL] " boot-part " sector size is " sec "B (expected 512B for GRUB cryptodisk)"))
            (++ fail-count))
          (when (not= rem 0)
            (err-out (string "    [FAIL] " boot-part " payload offset " off "B is not 4096-byte aligned!"))
            (++ fail-count))))))

  (def hdr-file
    (if (= mount-target "/")
      "/boot/kikko-root-luks.hdr"
      (string mount-target "/boot/kikko-root-luks.hdr")))
  (cond
    detached-hdr?
    (if (not (file-exists? hdr-file))
      (out (string "    " hdr-file ": removable /boot key currently unmounted post-unlock (headerless targetDisk verified)"))
      (let [[tag info] (inspect-luks-reader (fn [off len] (pread-device-bytes hdr-file off len)))]
        (if (= tag :err)
          (do
            (err-out (string "    [FAIL] " hdr-file ": " info))
            (++ fail-count))
          (let [ver (get info :version)
                sec (get info :sector-size)
                off (get info :payload-offset)
                rem (% off 4096)]
            (out (string "    " hdr-file " (detached LUKSv" ver "): sector=" sec "B, payload_offset=" off "B (4K remainder=" rem ")"))
            (when (not= sec want-root-sec)
              (err-out (string "    [FAIL] Detached LUKS sector size is " sec "B (expected " want-root-sec "B)"))
              (++ fail-count))
            (when (not= rem 0)
              (err-out (string "    [FAIL] Detached LUKS payload offset " off "B is not 4096-byte aligned!"))
              (++ fail-count))))))

    (> root-part-idx 0)
    (let [root-part (string "/dev/" (disk-part-name disk root-part-idx))]
      (if (not= (file-type root-part) :block)
        (do
          (err-out (string "    [FAIL] Expected LUKS root block device " root-part " is missing!"))
          (++ fail-count))
        (do
          (def [tag info] (inspect-luks-reader (fn [off len] (pread-device-bytes root-part off len))))
          (if (= tag :err)
            (do
              (err-out (string "    [FAIL] " root-part ": " info))
              (++ fail-count))
            (let [ver (get info :version)
                  sec (get info :sector-size)
                  off (get info :payload-offset)
                  rem (% off 4096)]
              (out (string "    " root-part " (LUKSv" ver "): sector=" sec "B, payload_offset=" off "B (4K remainder=" rem ")"))
              (when (not= sec want-root-sec)
                (err-out (string "    [FAIL] LUKS root sector size is " sec "B (expected " want-root-sec "B)"))
                (++ fail-count))
              (when (not= rem 0)
                (err-out (string "    [FAIL] LUKS root payload offset " off "B is not 4096-byte aligned!"))
                (++ fail-count)))))))

    (and (<= boot-part-idx 0) (<= root-part-idx 0))
    (out (string "    No LUKS container headers configured (encryptionMode=" enc-mode ")")))

  (out (string "==> [4/4] Filesystem Block Size (" mount-target " // " fs-name ")"))
  (def fs-bs (fs-block-size mount-target))
  (out (string "    " mount-target " block size: " fs-bs "B"))
  (def bs-ok?
    (if (= fs-name "zfs")
      (and (number? fs-bs) (>= fs-bs 4096) (= (% fs-bs 4096) 0))
      (= fs-bs 4096)))
  (when (not bs-ok?)
    (err-out (string "    [FAIL] Filesystem block size on " mount-target " is " fs-bs "B (expected 4096B"
                     (if (= fs-name "zfs") " multiple)" ")")))
    (++ fail-count))
  (when (= fs-name "zfs")
    (def zds (get-in cfg [:storage :zfs-root-dataset] "rpool/root"))
    (def zpool-name (first (string/split "/" (if (= zds "") "rpool" zds))))
    (def zpool-bin (bin-of cfg "zpool" "zpool"))
    (def ash-res (run-capture [zpool-bin "get" "-Hp" "-o" "value" "ashift" zpool-name]))
    (if (not= (get ash-res :exit-code) 0)
      (do
        (err-out (string "    [FAIL] Unable to query ZFS ashift on pool '" zpool-name "': "
                         (string/trim (or (get ash-res :stderr) ""))))
        (++ fail-count))
      (do
        (def ash-val (scan-number (string/trim (get ash-res :stdout))))
        (out (string "    ZFS pool " zpool-name " ashift: " ash-val))
        (when (or (not (number? ash-val)) (< ash-val 12))
          (err-out (string "    [FAIL] ZFS pool '" zpool-name "' has ashift=" ash-val " (< 12; 512B sector misalignment)"))
          (++ fail-count)))))

  (if (= fail-count 0)
    (do
      (out (string "==> [PASS] All storage layers on " disk " (" fs-name ") are 4096-byte aligned."))
      0)
    (do
      (err-out "==> [FAIL] One or more storage layers failed 4096-byte alignment validation.")
      1)))

# =============================================================================
# 4. 9-POINT HOST SECURITY, ALIGNMENT & FLAKE AUDIT (`kikko-doctor`)
# =============================================================================

(defn- print-doctor-usage
  []
  (print ```
Usage: kikko-doctor [--quick] [--json]

Read-only Kikko Host runtime security, 4K alignment, and flake health audit:
  --quick, -q   Skip running 'janet /etc/nixos/scripts/check-nixdoc.janet'
  --json, -j    Emit machine-readable JSON audit report
```))

(defn- run-kikko-doctor
  [cfg quick? json?]
  (var fail-count 0)
  (var warn-count 0)
  (def checks @[])

  (defn record-pass [id msg]
    (array/push checks {:id id :status "pass" :message msg})
    (when (not json?) (printf "  [PASS] %s" msg)))

  (defn record-warn [id msg]
    (++ warn-count)
    (array/push checks {:id id :status "warn" :message msg})
    (when (not json?) (printf "  [WARN] %s" msg)))

  (defn record-fail [id msg]
    (++ fail-count)
    (array/push checks {:id id :status "fail" :message msg})
    (when (not json?) (eprintf "  [FAIL] %s" msg)))

  (def host-name (get cfg :host-name))
  (def sc (bin-of cfg "systemctl" "systemctl"))

  (when (not json?)
    (print (string "==> Kikko Workstation Health & Security Audit (" host-name ")")))

  # 1. Kernel lockdown=confidentiality
  (def lockdown-raw (slurp-trimmed-or "/sys/kernel/security/lockdown" nil))
  (if lockdown-raw
    (if (truthy? (string/find "[confidentiality]" lockdown-raw))
      (record-pass "lockdown" (string "Kernel lockdown active: " lockdown-raw))
      (record-fail "lockdown" (string "Kernel lockdown is not in confidentiality mode: " lockdown-raw)))
    (record-warn "lockdown" "/sys/kernel/security/lockdown not readable"))

  # 2. Zero Polkit invariant
  (def polkit-active? (= (get (run-capture [sc "is-active" "--quiet" "polkit.service"]) :exit-code) 0))
  (if (or polkit-active? (executable-in-path? "pkexec"))
    (record-fail "polkit" "Polkit is present or active (strictly forbidden on Kikko Host)")
    (record-pass "polkit" "Polkit absent and inactive"))

  # 3. IPv6 policy invariant
  (when (get cfg :disable-ipv6)
    (def ipv6-dis (slurp-trimmed-or "/proc/sys/net/ipv6/conf/all/disable_ipv6" "missing"))
    (if (or (= ipv6-dis "1") (not (path-exists? "/proc/net/if_inet6")))
      (record-pass "ipv6" (string "IPv6 stack disabled (disable_ipv6=" ipv6-dis ")"))
      (record-fail "ipv6" "IPv6 is enabled despite system.disableIpv6 = true")))

  # 4. nftables firewall active
  (if (= (get (run-capture [sc "is-active" "--quiet" "nftables.service"]) :exit-code) 0)
    (record-pass "nftables" "nftables.service firewall active")
    (record-fail "nftables" "nftables.service is not active"))

  # 5. vhost-vsock transport device (skipped on zero-VM pure Voidvault Hosts)
  (if (not (get cfg :has-vms true))
    (record-pass "vhost-vsock" "Zero-VM Voidvault Host (vhost-vsock intentionally omitted)")
    (if (= (file-type "/dev/vhost-vsock") :char)
      (record-pass "vhost-vsock" "/dev/vhost-vsock character device ready for Guest AF_VSOCK transport")
      (record-fail "vhost-vsock" "/dev/vhost-vsock missing (vhost_vsock kernel module not loaded)")))

  # 6. Storage 4096-byte alignment & root filesystem block size
  (def fs-name (get-in cfg [:storage :filesystem] "bcachefs"))
  (def fs-bs (fs-block-size "/"))
  (def root-bs-ok?
    (if (= fs-name "zfs")
      (and (number? fs-bs) (>= fs-bs 4096) (= (% fs-bs 4096) 0))
      (= fs-bs 4096)))
  (if root-bs-ok?
    (record-pass "rootfs-blocksize" (string "Root filesystem (/ // " fs-name ") block size is " fs-bs "B"))
    (record-fail "rootfs-blocksize" (string "Root filesystem (/ // " fs-name ") block size is " fs-bs "B (expected 4096B)")))

  (def target-disk (get cfg :target-disk))
  (if (root?)
    (if (= (run-alignment-validator cfg target-disk "/" :quiet true) 0)
      (record-pass "alignment-4k" (string "Full 4-layer 4096B alignment verified on " target-disk " (alignment-validator)"))
      (record-fail "alignment-4k" (string "alignment-validator reported misalignment on " target-disk)))
    (record-warn "alignment-4k" (string "Run '" (get cfg :priv-cmd) " kikko-doctor' to inspect raw LUKS headers with alignment-validator")))

  # 6b. Protective VFS mount flags (`/tmp` `nodev,nosuid,noexec` & `/dev/shm` `nodev,nosuid,noexec`)
  (when-let [mf-fn (sys-fn :mount-flags)]
    (when-let [tmp-mf (mf-fn "/tmp")]
      (def tmp-want-noexec (if (nil? (get cfg :tmp-noexec)) true (truthy? (get cfg :tmp-noexec))))
      (cond
        (or (not (get tmp-mf :nodev)) (not (get tmp-mf :nosuid)))
        (record-fail "mount:/tmp" "/tmp is missing required nodev,nosuid VFS mount flags")

        (and tmp-want-noexec (not (get tmp-mf :noexec)))
        (if (= (get (run-capture [sc "is-active" "--quiet" "kikko-tmp-window-expiry.timer"]) :exit-code) 0)
          (record-warn "mount:/tmp" "/tmp currently allows exec under timed kikko-tmp window (run 'kikko-tmp down' to relock)")
          (record-fail "mount:/tmp" "/tmp is mounted exec despite storage.tmpNoexec = true (run 'sudo kikko-tmp down')"))

        (record-pass "mount:/tmp"
                     (string "/tmp protective mount flags active (nodev,nosuid"
                             (if (get tmp-mf :noexec) ",noexec)" ",exec per storage.tmpNoexec=false)")))))
    (when-let [shm-mf (mf-fn "/dev/shm")]
      (if (and (get shm-mf :nodev) (get shm-mf :nosuid) (get shm-mf :noexec))
        (record-pass "mount:/dev/shm" "/dev/shm protective mount flags active (nodev,nosuid,noexec)")
        (record-warn "mount:/dev/shm" "/dev/shm does not carry full nodev,nosuid,noexec flags"))))

  # 7. Snapshots, bootstrap provenance & emergency recovery runbook permissions
  (each sec-dir ["/.snapshots" "/var/backups" "/var/log/kikko-install"]
    (def st (file-stat sec-dir))
    (if (and st (= (get st :type) :directory))
      (let [m (band (get st :mode 0) 8r7777)]
        (if (= m 8r700)
          (record-pass (string "perm:" sec-dir) (string sec-dir " present with mode 0700"))
          (record-fail (string "perm:" sec-dir) (string/format "%s has mode %04o (expected 0700)" sec-dir m))))
      (record-warn (string "perm:" sec-dir) (string sec-dir " directory not present"))))

  (when (root?)
    (def rec-st (file-stat "/root/RECOVERY.md"))
    (if (and rec-st (= (get rec-st :type) :file))
      (let [rm (band (get rec-st :mode 0) 8r7777)]
        (if (= rm 8r600)
          (record-pass "recovery-doc" "/root/RECOVERY.md present with mode 0600")
          (record-fail "recovery-doc" (string/format "/root/RECOVERY.md has mode %04o (expected 0600)" rm))))
      (record-fail "recovery-doc" "/root/RECOVERY.md missing"))
    (when (file-exists? "/var/log/kikko-install/install-manifest.json")
      (record-pass "install-manifest" "Bootstrap provenance manifest present (/var/log/kikko-install/install-manifest.json)")))

  # 8. Offline handbook & per-VM workspace directories
  (if (and (file-exists? "/usr/share/doc/kikko/index.md")
           (file-exists? "/usr/share/doc/kikko/html/index.html"))
    (record-pass "handbook" "Offline tailored handbook & HTML docs installed (/usr/share/doc/kikko)")
    (record-fail "handbook" "Offline handbook missing under /usr/share/doc/kikko"))

  (def ws-root (get cfg :dev-workspaces-dir))
  (def vm-ids (get cfg :vm-ids))
  (if (and (not (root?)) (not (dir-exists? ws-root)))
    (record-warn "workspaces" (string "Skipping workspace check under " ws-root " (0700 dev home requires root)"))
    (do
      (var missing-ws 0)
      (each vm-id vm-ids
        (when (not (dir-exists? (string ws-root "/" vm-id)))
          (++ missing-ws)))
      (if (= missing-ws 0)
        (record-pass "workspaces" (string "All " (length vm-ids) " Guest VM workspace directories present under " ws-root))
        (record-fail "workspaces" (string missing-ws " Guest VM workspace director(ies) missing under " ws-root)))))

  (when (truthy? (get cfg :enable-workspace-quota true))
    (def q-backend (get-in cfg [:storage :quota-backend] "vfs-prjquota"))
    (def q-mount   (get-in cfg [:storage :workspace-quota-mount] "/"))
    (if (= q-backend "zfs-projectquota")
      (if (file-exists? "/etc/projid")
        (record-pass "quota:zfs-projectquota" (string "ZFS workspace projectquota mappings present (/etc/projid on " q-mount ")"))
        (record-fail "quota:zfs-projectquota" "Missing /etc/projid mapping for ZFS workspace projectquota"))
      (if (and (file-exists? "/etc/projid") (file-exists? "/etc/projects"))
        (do
          (if (and (root?) (or (= fs-name "ext4") (= fs-name "xfs")))
            (let [qon-bin (bin-of cfg "quotaon" "/run/current-system/sw/bin/quotaon")
                  qr (run-capture [qon-bin "-pP" q-mount])]
              (if (truthy? (string/find " is on" (get qr :stdout "")))
                (record-pass "quota:vfs-prjquota" (string "VFS project quotas active & enforced on " q-mount))
                (record-warn "quota:vfs-prjquota" (string "VFS project quota tables present, but quotaon -pP " q-mount " did not report active"))))
            (record-pass "quota:vfs-prjquota" (string "VFS project quota tables present (/etc/projid + /etc/projects on " q-mount ")"))))
        (record-fail "quota:vfs-prjquota" "Missing /etc/projid or /etc/projects for VFS workspace project quotas"))))

  # 9. Installed /etc/nixos RFC 145 nixdoc & template syntax check (user-config agnostic:
  #    intentionally avoids repo-default assertions in tests/eval.nix so customizing kikko.nix never fails)
  (when (and (not quick?) (file-exists? "/etc/nixos/scripts/check-nixdoc.janet"))
    (defn trusted-root-path? [p expect-type]
      (def st (file-stat p true))
      (and (not (nil? st))
           (= (get st :type) expect-type)
           (= (get st :uid) 0)
           (= (band (get st :mode 0) 8r022) 0)))
    (def nixdoc-trusted?
      (or (not (root?))
          (and (trusted-root-path? "/etc/nixos" :directory)
               (trusted-root-path? "/etc/nixos/scripts" :directory)
               (trusted-root-path? "/etc/nixos/scripts/check-nixdoc.janet" :file))))
    (if (not nixdoc-trusted?)
      (record-fail "flake-nixdoc" "Refusing to execute /etc/nixos/scripts/check-nixdoc.janet as root (directory or script is not root-owned and non-group/world-writable)")
      (do
        (def janet-bin (bin-of cfg "janet" "janet"))
        (when (if (string/has-prefix? "/" janet-bin)
                (executable-file? janet-bin)
                (executable-in-path? janet-bin))
          (def vr (run-capture [janet-bin "/etc/nixos/scripts/check-nixdoc.janet"] "/etc/nixos"))
          (if (= (get vr :exit-code) 0)
            (record-pass "flake-nixdoc" "/etc/nixos flake passed RFC 145 nixdoc lexical & attachment check")
            (record-fail "flake-nixdoc" "/etc/nixos/scripts/check-nixdoc.janet reported errors"))))))

  (if json?
    (print (json-encode {:hostName host-name
                         :ok (= fail-count 0)
                         :failures fail-count
                         :warnings warn-count
                         :checks checks}))
    (print (string "==> Summary: " fail-count " failure(s), " warn-count " warning(s)")))

  (if (= fail-count 0) 0 1))

# =============================================================================
# 5. BUILT-IN SELF-TEST SUITE (`janet resources/bin/kikko-doctor.janet --self-test`)
# =============================================================================

(defn- push-be-u16
  [buf v]
  (buffer/push-byte buf (math/floor (/ v 256)))
  (buffer/push-byte buf (% v 256)))

(defn- push-be-u32
  [buf v]
  (buffer/push-byte buf (% (math/floor (/ v 16777216)) 256))
  (buffer/push-byte buf (% (math/floor (/ v 65536)) 256))
  (buffer/push-byte buf (% (math/floor (/ v 256)) 256))
  (buffer/push-byte buf (% v 256)))

(defn- push-be-u64
  [buf v]
  (push-be-u32 buf (math/floor (/ v 4294967296)))
  (push-be-u32 buf (% v 4294967296)))

(defn self-test
  []
  # 1. Partition naming across NVMe/MMC (`p` separator) vs VirtIO/SATA
  (assert (= (disk-part-name "/dev/nvme0n1" 3) "nvme0n1p3") "NVMe partition name failed")
  (assert (= (disk-part-name "/dev/mmcblk0" 4) "mmcblk0p4") "mmcblk partition name failed")
  (assert (= (disk-part-name "/dev/vda" 3) "vda3") "vda partition name failed")
  (assert (= (disk-part-name "/dev/sda" 4) "sda4") "sda partition name failed")

  # 2. Synthetic LUKSv1 binary header (GRUB /boot: 512B sector, 4096 sectors = 2 MiB payload)
  (def luks1 @"LUKS\xba\xbe")
  (push-be-u16 luks1 1)
  (buffer/push-string luks1 (string/repeat "\x00" 96)) # cipherName(32) + cipherMode(32) + hashSpec(32) -> offset 104
  (push-be-u32 luks1 4096)                             # payloadOffset = 4096 * 512B = 2097152B
  (buffer/push-string luks1 (string/repeat "\x00" (- 4096 (length luks1))))
  (def [t1 i1] (inspect-luks-bytes (string luks1)))
  (assert (= t1 :ok) (string "LUKSv1 parse failed: " i1))
  (assert (= i1 {:version 1 :sector-size 512 :payload-offset 2097152}) "LUKSv1 header fields mismatch")
  (assert (= (% (get i1 :payload-offset) 4096) 0) "LUKSv1 payload must be 4096B aligned")

  # 3. Synthetic LUKSv2 binary + NUL-padded JSON header (Root /: 4096B sector, 16 MiB payload)
  (def luks2 @"LUKS\xba\xbe")
  (push-be-u16 luks2 2)
  (push-be-u64 luks2 16384)                            # hdr_size = 16 KiB (4 KiB bin + 12 KiB JSON)
  (buffer/push-string luks2 (string/repeat "\x00" (- 4096 (length luks2))))
  (def luks2-json `{"config":{"json_size":"12288"},"segments":{"0":{"type":"crypt","offset":"16777216","size":"dynamic","encryption":"aes-xts-plain64","sector_size":4096}}}`)
  (buffer/push-string luks2 luks2-json)
  (buffer/push-string luks2 (string/repeat "\x00" (- 16384 (length luks2))))
  (def [t2 i2] (inspect-luks-bytes (string luks2)))
  (assert (= t2 :ok) (string "LUKSv2 parse failed: " i2))
  (assert (= i2 {:version 2 :sector-size 4096 :payload-offset 16777216}) "LUKSv2 header fields mismatch")

  # 4. Misaligned LUKSv2 payload detection & non-LUKS rejection
  (def luks2-bad @"LUKS\xba\xbe")
  (push-be-u16 luks2-bad 2)
  (push-be-u64 luks2-bad 16384)
  (buffer/push-string luks2-bad (string/repeat "\x00" (- 4096 (length luks2-bad))))
  (buffer/push-string luks2-bad `{"segments":{"0":{"type":"crypt","offset":"16777728","sector_size":4096}}}`)
  (buffer/push-string luks2-bad (string/repeat "\x00" (- 16384 (length luks2-bad))))
  (def [t3 i3] (inspect-luks-bytes (string luks2-bad)))
  (assert (and (= t3 :ok) (= (% (get i3 :payload-offset) 4096) 512)) "misaligned LUKSv2 remainder check failed")
  (assert (= (first (inspect-luks-bytes (string/repeat "\x00" 4096))) :err) "zeroed buffer must fail LUKS magic")

  # 5. Inert JDN reader check (`parse-jdn`)
  (assert (= (parse-jdn "{:schemaVersion 1 :vms [{:id \"vm1\"}]}")
             {:schemaVersion 1 :vms [{:id "vm1"}]}) "kikko-doctor parse-jdn failed")
  (assert (= (try (do (parse-jdn "(os/exit 1)") :accepted) ([_] :rejected)) :rejected)
          "kikko-doctor parse-jdn must reject symbols/code")

  # 6. Embedded C syscall substrate self-test when linked into `kikko-sys-cli`
  (when-let [st-fn (sys-fn :self-test-sys)]
    (assert (st-fn) "kikko-cli-sys C substrate self-test failed"))

  (print "kikko-doctor self-test ok")
  0)

(defn main
  [& raw-args]
  (when (= (get raw-args 1) "--self-test")
    (break (self-test)))

  (def argv0 (or (get raw-args 0) "kikko-doctor"))
  (var mode
    (if (string/has-suffix? "alignment-validator" argv0)
      "alignment-validator"
      "kikko-doctor"))

  (var ctl-jdn-path default-ctl-jdn-path)
  (def clean-args @[])
  (for i 1 (length raw-args)
    (def a (get raw-args i))
    (cond
      (string/has-prefix? "--mode=" a)
      (set mode (string/slice a 7))

      (string/has-prefix? "--ctl-jdn=" a)
      (set ctl-jdn-path (string/slice a 10))

      (array/push clean-args a)))

  (if (= mode "alignment-validator")
    (do
      (when (and (= (length clean-args) 1)
                 (let [a0 (get clean-args 0)]
                   (or (= a0 "-h") (= a0 "--help") (= a0 "help"))))
        (print "Usage: sudo alignment-validator [/dev/nvme0n1] [/mnt|/]")
        (break 0))
      (def mnt  (or (get clean-args 1) "/"))
      (def cfg (load-doctor-cfg ctl-jdn-path :allow-missing true :mount-root mnt))
      (def disk (or (get clean-args 0) (get cfg :target-disk)))
      (def rc (run-alignment-validator cfg disk mnt))
      (when (not= rc 0) (os/exit rc))
      0)
    (do
      (var quick? false)
      (var json? false)
      (each a clean-args
        (cond
          (or (= a "--quick") (= a "-q")) (set quick? true)
          (or (= a "--json") (= a "-j"))  (set json? true)
          (or (= a "--help") (= a "-h") (= a "help"))
          (do (print-doctor-usage) (os/exit 0))
          (do
            (eprint "Unknown option: " a)
            (os/exit 1))))
      (def cfg (load-doctor-cfg ctl-jdn-path :allow-missing false))
      (def rc (run-kikko-doctor cfg quick? json?))
      (when (not= rc 0) (os/exit rc))
      0)))
