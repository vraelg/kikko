#!/usr/bin/env janet
# resources/bin/kikko-vm-launch.janet
# =============================================================================
# Kikko Host VM Hypervisor Launcher, Closure Stager & Graceful ACPI Stopper
# =============================================================================
# Embedded inside static-PIE `kikko-vm-cli` (`resources/c/kikko-vm-cli-main.c`)
# and invoked via multicall symlinks or `--mode=...`:
#   - `start-ai-vm-instance <id>`          (`ai-vm@.service` `ExecStart`)
#   - `start-kikko-app-vm-instance <key>`  (`kikko-app-vm@.service` `ExecStart`)
#   - `--mode=prepare-closure-store <jdn>` (`ExecStartPre` `hardlink-virtiofs`)
#   - `--mode=gc-closure-stores`           (activation closure store GC)
#   - `--mode=acpi-stop <sandbox|app> <id>` (`ExecStop` direct AF_UNIX QMP/CH/crosvm)
#
# Zero Bash, zero `source *.conf`, zero `socat`, zero `sleep 0.05` polling loops.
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
  "Strictly parse a single inert JDN form (rejecting symbols, code forms, and trailing data)."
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

(defn valid-instance-name?
  "Enforce `^[A-Za-z0-9][A-Za-z0-9._-]*$` with zero `..` traversal."
  [name]
  (and (string? name)
       (> (length name) 0)
       (<= (length name) 96)
       (nil? (string/find ".." name))
       (not (nil? (peg/match '(* (range "az" "AZ" "09")
                                 (any (+ (range "az" "AZ" "09") "." "_" "-"))
                                 -1)
                             name)))))

(defn valid-profile-key?
  [k]
  (and (string? k)
       (> (length k) 0)
       (<= (length k) 64)
       (nil? (string/find ".." k))
       (not (nil? (peg/match '(* (some (+ (range "az" "AZ" "09") "." "_" "-")) -1) k)))))

(defn compute-guest-vcpus
  "Compute `max(2, ceil(host_cpus * max_cpu_pct / 100))`."
  [host-cpus max-cpu-pct]
  (def hc (max 1 (math/floor (or host-cpus 2))))
  (def pct (max 1 (min 100 (math/floor (or max-cpu-pct 50)))))
  (max 2 (math/floor (/ (+ (* hc pct) 99) 100))))

(defn compute-guest-mem-mib
  "Compute `max(min_mib, floor(host_mem_kib * max_ram_pct / (100 * 1024)))`."
  [host-mem-kib max-ram-pct min-mib]
  (def hk (max 0 (math/floor (or host-mem-kib 0))))
  (def pct (max 1 (min 100 (math/floor (or max-ram-pct 50)))))
  (max min-mib (math/floor (/ (* hk pct) (* 100 1024)))))

(defn udp-forwards-port?
  "Return true when comma-separated `fwd-udp` contains exact decimal port `port-str`."
  [fwd-udp port-str]
  (and (string? fwd-udp)
       (not= fwd-udp "")
       (truthy? (some |(= $ port-str) (string/split "," fwd-udp)))))

(defn- file-stat
  [path &opt lstat?]
  (if-let [f (sys-fn :file-stat)]
    (f path (truthy? lstat?))
    (try ((if lstat? os/lstat os/stat) path) ([_] nil))))

(defn- path-type
  [path &opt lstat?]
  (when-let [st (file-stat path lstat?)]
    (or (get st :type) (get st :mode))))

(defn- dir-exists? [p] (= (path-type p) :directory))
(defn- file-exists? [p] (not (nil? (file-stat p))))
(defn- regular-file? [p] (let [t (path-type p)] (or (= t :regular) (= t :file))))
(defn- socket-exists? [p] (= (path-type p true) :socket))

(defn- ensure-dir!
  [dir]
  (def segs (filter |(not= $ "") (string/split "/" dir)))
  (var cur "")
  (each seg segs
    (set cur (string cur "/" seg))
    (when (not (dir-exists? cur))
      (try (os/mkdir cur) ([_] nil)))))

(defn- rm-quiet!
  [path]
  (try (os/rm path) ([_] nil)))

(defn- rm-rf!
  "Recursively remove a path (never following symlinks)."
  [path]
  (def st (file-stat path true))
  (when (nil? st) (break true))
  (if (= (get st :type) :directory)
    (do
      (try
        (each ent (os/dir path)
          (rm-rf! (string path "/" ent)))
        ([_] nil))
      (try (os/rmdir path) ([_] nil)))
    (rm-quiet! path))
  true)

(defn- read-trusted-root-jdn
  "TOCTOU-free load of a root-owned (`0:0`, non-group/world-writable) JDN file."
  [path]
  (def raw-bytes
    (if-let [rf (sys-fn :read-root-file)]
      (do
        # Verify `/etc/kikko` hierarchy when reading under `/etc/kikko/`
        (when (string/has-prefix? "/etc/kikko/" path)
          (each d ["/etc" "/etc/kikko"]
            (def dst (file-stat d))
            (when (or (nil? dst)
                      (not= (get dst :type) :directory)
                      (not= (get dst :uid) 0)
                      (not= (band (get dst :mode 0) 8r022) 0))
              (eprint "Error: Refusing VM config " path " (parent directory " d " is not root-owned non-writable)")
              (os/exit 1))))
        (def s (rf path))
        (when (nil? s)
          (eprint "Error: Refusing missing or non-root VM config " path)
          (os/exit 1))
        s)
      (do
        (def st (file-stat path))
        (when (or (nil? st)
                  (not= (get st :uid 0) 0)
                  (not= (get st :gid 0) 0)
                  (not= (band (get st :mode 0) 8r022) 0))
          (eprint "Error: Refusing missing or non-root VM config " path)
          (os/exit 1))
        (slurp path))))
  (try
    [raw-bytes (parse-jdn raw-bytes)]
    ([err]
      (eprint "Error: Failed to parse JDN config " path ": " err)
      (os/exit 1))))

(defn- run-cmd
  [argv &opt stdin-str]
  (def opts (if stdin-str {:in :pipe :out :pipe :err :pipe} {:out :pipe :err :pipe}))
  (def proc (os/spawn argv :p opts))
  (when stdin-str
    (:write (get proc :in) stdin-str)
    (:close (get proc :in)))
  (def out (string (:read (get proc :out) :all)))
  (def err (string (:read (get proc :err) :all)))
  (:close (get proc :out))
  (:close (get proc :err))
  (def rc (os/proc-wait proc))
  {:exit-code rc :stdout out :stderr err})

(defn- wait-for-sock!
  [sock label helpers &opt timeout-ms]
  (def tms (or timeout-ms 6000))
  (def ok
    (if-let [wp (sys-fn :wait-path)]
      (wp sock :socket tms)
      (do
        (var found false)
        (for _ 0 (math/ceil (/ tms 50))
          (when (socket-exists? sock) (set found true) (break))
          (os/sleep 0.05))
        found)))
  (when (not ok)
    (when-let [kp (sys-fn :kill-pid)]
      (each p helpers (kp p 15)))
    (eprint "Error: Timed out waiting for " label " socket (" sock ").")
    (os/exit 1)))

(defn- spawn-helper!
  [prog argv helpers]
  (def sd (sys-fn :spawn-detached))
  (when (nil? sd)
    (eprint "Error: :spawn-detached unavailable in runtime")
    (os/exit 1))
  (def pid (sd prog argv {:setsid false :null-stdio false}))
  (when (nil? pid)
    (when-let [kp (sys-fn :kill-pid)]
      (each p helpers (kp p 15)))
    (eprint "Error: Failed to spawn helper " prog)
    (os/exit 1))
  (array/push helpers pid)
  pid)

(defn- ensure-ext4-root-disk!
  [rt disk-img disk-gib label]
  (when (regular-file? disk-img) (break true))
  (print "Creating unencrypted " disk-gib "G sparse ext4 image for " label "...")
  (def tmp-img (string disk-img ".tmp"))
  (rm-quiet! tmp-img)
  (def bins (get rt :bins {}))
  (def trunc-bin (get bins :truncate "truncate"))
  (def mkfs-bin (get bins :mkfsExt4 "mkfs.ext4"))
  (def debugfs-bin (get bins :debugfs "debugfs"))

  (def tr (run-cmd [trunc-bin "-s" (string disk-gib "G") tmp-img]))
  (when (not= (get tr :exit-code) 0)
    (rm-quiet! tmp-img)
    (eprint "Error: truncate failed for " tmp-img ": " (get tr :stderr))
    (os/exit 1))

  (def mr (run-cmd [mkfs-bin "-F" "-L" "nixos" "-E" "root_owner=0:0,root_perms=0755" tmp-img]))
  (when (not= (get mr :exit-code) 0)
    (rm-quiet! tmp-img)
    (eprint "Error: mkfs.ext4 failed for " tmp-img ": " (get mr :stderr))
    (os/exit 1))

  (def seed-script
    (string "mkdir /nix\n"
            "mkdir /nix/.ro-store\n"
            "mkdir /nix/.rw-store\n"
            "mkdir /nix/.rw-store/upper\n"
            "mkdir /nix/.rw-store/work\n"
            "mkdir /nix/store\n"))
  (run-cmd [debugfs-bin "-w" tmp-img] seed-script)

  (def vr (run-cmd [debugfs-bin "-R" "stat /nix/.rw-store/work" tmp-img]))
  (when (nil? (string/find "Type: directory" (get vr :stdout "")))
    (rm-quiet! tmp-img)
    (eprint "Error: Failed to pre-seed /nix/.rw-store inside " tmp-img)
    (os/exit 1))
  (os/rename tmp-img disk-img)
  true)

(defn- write-booted-jdn!
  [run-dir raw-bytes]
  (def p (string run-dir "/booted.jdn"))
  (def tmp (string run-dir "/.booted.jdn.tmp." (os/getpid)))
  (spit tmp raw-bytes)
  (try (os/chmod tmp 8r640) ([_] nil))
  (os/rename tmp p))

(defn build-guest-cmdline
  "Purely construct the Linux kernel command line for a Sandbox or App VM.
  Includes `root=fstab` for NixOS `boot.initrd.systemd` Stage-1 mounting and
  optional Guest `boot.kernelParams` from `<toplevel>/kernel-params` when present."
  [vm rt is-app?]
  (def toplevel (get vm :toplevel))
  (def extra-kparams
    (if (and (string? toplevel) (file-exists? (string toplevel "/kernel-params")))
      (let [s (string/trim (try (slurp (string toplevel "/kernel-params")) ([_] "")))]
        (if (not= s "") (string " " s) ""))
      ""))
  (def serial-str (if (get vm :serialConsole true) "console=ttyS0,115200n8" "quiet loglevel=0"))
  (def ipv6-str (if (and (get rt :disableIpv6 true)
                         (not (string/find "ipv6.disable=1" extra-kparams)))
                  " ipv6.disable=1"
                  ""))
  (def vm-id (if is-app? (get vm :appKey) (get vm :id)))
  (def vm-role (if is-app? (get vm :appKey) (get vm :role "sandbox")))
  (def def-audio (if is-app? 6200 110001))
  (def def-fido  (if is-app? 7200 210001))
  (def def-clip  (if is-app? 8200 310001))
  (string "root=fstab init=" toplevel "/init "
          serial-str ipv6-str extra-kparams
          " kikko.vm_id=" vm-id
          " kikko.vm_role=" vm-role
          " kikko.vsock_port=" (get vm :vsockPort)
          " kikko.audio_port=" (or (get vm :audioPort) def-audio)
          " kikko.fido2_port=" (or (get vm :fido2Port) def-fido)
          " kikko.clip_port=" (or (get vm :clipPort) def-clip)
          " kikko.fwd_tcp=" (or (get vm :fwdTcp) "")
          " kikko.fwd_udp=" (or (get vm :fwdUdp) "")
          " regInfo=/nix/store/nix-path-registration"))

# =============================================================================
# 1. SANDBOX VM LAUNCHER (`start-ai-vm-instance <id>`)
# =============================================================================

(defn- handle-start-ai-vm
  [instance]
  (when (not (valid-instance-name? instance))
    (eprint "Error: Invalid VM instance name '" instance "'.")
    (os/exit 1))
  (def [_ rt] (read-trusted-root-jdn default-runtime-jdn))
  (def jdn-path (string "/etc/kikko/vms/" instance ".jdn"))
  (def [raw-vm vm] (read-trusted-root-jdn jdn-path))

  (def bins (get rt :bins {}))
  (def run-dir (string "/run/ai-vm-" instance))
  (def state-dir (string (get rt :vmBaseStateDir "/var/lib/ai-vms") "/" instance))
  (def work-dir (string (get rt :devWorkspacesDir "/home/dev/workspaces") "/" instance))
  (def disk-img (string state-dir "/root.ext4.img"))
  (def console-sock (string run-dir "/console.sock"))
  (def admin-sock (string run-dir "/admin-console.sock"))
  (def qmp-sock (string run-dir "/qmp.sock"))

  (ensure-dir! state-dir)
  (ensure-dir! work-dir)
  (rm-quiet! console-sock)
  (rm-quiet! admin-sock)
  (rm-quiet! qmp-sock)

  (ensure-ext4-root-disk! rt disk-img (get vm :diskSizeGiB 32)
                          (string "VM " instance " [" (get vm :role "sandbox") "]"))
  (write-booted-jdn! run-dir raw-vm)

  (def host-cpus (if-let [f (sys-fn :nproc)] (f) 4))
  (def host-mem-kib (if-let [f (sys-fn :sysinfo-mem-kib)] (or (f) (* 8 1024 1024)) (* 8 1024 1024)))
  (def guest-vcpus (compute-guest-vcpus host-cpus (get vm :maxCpuPercent 50)))
  (def guest-mem-mib (compute-guest-mem-mib host-mem-kib (get vm :maxRamPercent 50) 4096))

  (def helpers @[])
  (def store-backend (get vm :storeBackend "squashfs"))
  (def profile-key (get vm :profileKey ""))
  (def closure-dir (string "/nix/.kikko-vm-closures/" profile-key))

  (var machine-spec "q35,accel=kvm")
  (def store-args @[])
  (if (= store-backend "hardlink-virtiofs")
    (do
      (def vfs-bin (get bins :virtiofsd ""))
      (when (or (= vfs-bin "") (not (file-exists? vfs-bin)))
        (eprint "Error: hardlink-virtiofs storeBackend requested for VM " instance ", but virtiofsd is unavailable.")
        (os/exit 1))
      (when (not (regular-file? (string closure-dir "/.ready")))
        (eprint "Error: Isolated closure directory " closure-dir " was not prepared for VM " instance ".")
        (os/exit 1))
      (def store-sock (string run-dir "/vfs-ro-store.sock"))
      (rm-quiet! store-sock)
      (spawn-helper! vfs-bin
                     [vfs-bin (string "--socket-path=" store-sock)
                      (string "--shared-dir=" closure-dir)
                      "--sandbox=none" "--readonly" "--log-level=error"]
                     helpers)
      (wait-for-sock! store-sock "virtiofsd ro-store" helpers)
      (set machine-spec (string machine-spec ",memory-backend=mem"))
      (array/concat store-args
                    ["-object" (string "memory-backend-memfd,id=mem,size=" guest-mem-mib "M,share=on")
                     "-chardev" (string "socket,id=char_ro_store,path=" store-sock)
                     "-device" "vhost-user-fs-pci,queue-size=1024,chardev=char_ro_store,tag=kikko_ro_store"]))
    (array/concat store-args
                  ["-drive" (string "file=" (get vm :storeImg) ",if=none,id=drv_store,format=raw,readonly=on")
                   "-device" "virtio-blk-pci,drive=drv_store,serial=kikko-ro-store"]))

  (def net-mode (get vm :netMode "slirp"))
  (when (= net-mode "passt")
    (def passt-bin (get bins :passt ""))
    (when (or (= passt-bin "") (not (file-exists? passt-bin)))
      (eprint "Error: passt network mode requested for VM " instance ", but passt is unavailable.")
      (os/exit 1))
    (def passt-sock (string run-dir "/passt.sock"))
    (rm-quiet! passt-sock)
    (def passt-argv @[passt-bin "-f" "-q" "-4" "--socket" passt-sock])
    (array/concat passt-argv (get vm :passtFwdArgs []))
    (spawn-helper! passt-bin passt-argv helpers)
    (wait-for-sock! passt-sock "passt" helpers)
    (when (udp-forwards-port? (get vm :fwdUdp "") "53317")
      (def mcast-bin (get bins :kikkoMcastJoin ""))
      (when (and (not= mcast-bin "") (file-exists? mcast-bin))
        (spawn-helper! mcast-bin [mcast-bin "224.0.0.167"] helpers))))

  (def qemu-bin (get bins :qemu))
  (def cmdline (build-guest-cmdline vm rt false))
  (def qemu-argv
    @[qemu-bin
      "-name" (string "ai-dev-vm-" instance "-" (get vm :role "sandbox"))
      "-machine" machine-spec
      "-cpu" "host"
      "-smp" (string guest-vcpus)
      "-m" (string guest-mem-mib "M")
      "-nographic"
      "-nodefaults"
      "-sandbox" "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
      "-kernel" (get vm :kernel)
      "-initrd" (get vm :initrd)
      "-append" cmdline
      "-drive" (string "file=" disk-img ",if=virtio,format=raw,cache=writeback,discard=unmap")])
  (array/concat qemu-argv store-args)
  (array/concat qemu-argv
                ["-qmp" (string "unix:" qmp-sock ",server=on,wait=off")
                 "-serial" (if (get vm :serialConsole true) "stdio" "none")
                 "-fsdev" (string "local,id=workspace_dev,path=" work-dir ",security_model=mapped-xattr,fmode=0660,dmode=0770")
                 "-device" "virtio-9p-pci,fsdev=workspace_dev,mount_tag=workspace"
                 "-device" "virtio-serial-pci,id=virtio-serial0"
                 "-chardev" (string "socket,id=charconsole0,path=" console-sock ",server=on,wait=off")
                 "-device" "virtconsole,chardev=charconsole0,nr=0,name=org.qemu.console.shell.0"
                 "-chardev" (string "socket,id=charconsole1,path=" admin-sock ",server=on,wait=off")
                 "-device" "virtconsole,chardev=charconsole1,nr=1,name=org.qemu.console.admin.0"
                 "-device" "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on"])
  (when (file-exists? "/dev/vhost-vsock")
    (array/concat qemu-argv ["-device" (string "vhost-vsock-pci,guest-cid=" (get vm :guestCid))]))
  (array/concat qemu-argv (get vm :shareArgs []))
  (array/concat qemu-argv (get vm :netArgs []))

  (def sup (sys-fn :supervise))
  (os/exit (sup qemu-bin qemu-argv helpers)))

# =============================================================================
# 2. APP VM MULTI-BACKEND LAUNCHER (`start-kikko-app-vm-instance <appKey>`)
# =============================================================================

(defn- handle-start-app-vm
  [instance]
  (when (not (valid-instance-name? instance))
    (eprint "Error: Invalid App VM instance name '" instance "'.")
    (os/exit 1))
  (def [_ rt] (read-trusted-root-jdn default-runtime-jdn))
  (def jdn-path (string "/etc/kikko/app-vms/" instance ".jdn"))
  (def [raw-vm vm] (read-trusted-root-jdn jdn-path))

  (def bins (get rt :bins {}))
  (def app-key (get vm :appKey instance))
  (def run-dir (string "/run/kikko-app-" app-key))
  (def state-dir (string (get rt :vmBaseStateDir "/var/lib/ai-vms") "/" app-key))
  (def work-dir (string (get rt :devWorkspacesDir "/home/dev/workspaces") "/" app-key))
  (def disk-img (string state-dir "/root.ext4.img"))
  (def console-sock (string run-dir "/console.sock"))
  (def qmp-sock (string run-dir "/qmp.sock"))
  (def ch-api-sock (string run-dir "/ch-api.sock"))
  (def crosvm-sock (string run-dir "/crosvm.sock"))

  (ensure-dir! state-dir)
  (ensure-dir! work-dir)
  (rm-quiet! console-sock)
  (rm-quiet! qmp-sock)
  (rm-quiet! ch-api-sock)
  (rm-quiet! crosvm-sock)

  (ensure-ext4-root-disk! rt disk-img (get vm :diskSizeGiB 16) (string "App VM [" app-key "]"))
  (write-booted-jdn! run-dir raw-vm)

  (def host-cpus (if-let [f (sys-fn :nproc)] (f) 4))
  (def host-mem-kib (if-let [f (sys-fn :sysinfo-mem-kib)] (or (f) (* 8 1024 1024)) (* 8 1024 1024)))
  (def guest-vcpus (compute-guest-vcpus host-cpus (get vm :maxCpuPercent 50)))
  (def guest-mem-mib (compute-guest-mem-mib host-mem-kib (get vm :maxRamPercent 35) 2048))

  (def helpers @[])
  (def hv (get vm :hypervisor "qemu-kvm"))
  (def store-backend (get vm :storeBackend "squashfs"))
  (def net-mode (get vm :netMode "slirp"))
  (def profile-key (get vm :profileKey ""))
  (def closure-dir (string "/nix/.kikko-vm-closures/" profile-key))
  (def cmdline (build-guest-cmdline vm rt true))
  (def serial? (get vm :serialConsole true))
  (def vfs-bin (get bins :virtiofsd ""))
  (def passt-bin (get bins :passt ""))
  (def mcast-bin (get bins :kikkoMcastJoin ""))
  (def sup (sys-fn :supervise))

  (defn require-closure-ready! []
    (when (not (regular-file? (string closure-dir "/.ready")))
      (eprint "Error: Isolated closure store " closure-dir " was not prepared by ExecStartPre.")
      (os/exit 1)))

  (defn maybe-spawn-mcast! []
    (when (and (udp-forwards-port? (get vm :fwdUdp "") "53317")
               (not= mcast-bin "") (file-exists? mcast-bin))
      (spawn-helper! mcast-bin [mcast-bin "224.0.0.167"] helpers)))

  (case hv
    "qemu-kvm"
    (do
      (var machine-spec "q35,accel=kvm")
      (def store-args @[])
      (if (= store-backend "hardlink-virtiofs")
        (do
          (require-closure-ready!)
          (def store-sock (string run-dir "/vfs-ro-store.sock"))
          (rm-quiet! store-sock)
          (spawn-helper! vfs-bin
                         [vfs-bin (string "--socket-path=" store-sock)
                          (string "--shared-dir=" closure-dir)
                          "--readonly" "--sandbox=none" "--cache=always"]
                         helpers)
          (wait-for-sock! store-sock "virtiofsd ro-store" helpers)
          (set machine-spec (string machine-spec ",memory-backend=mem0"))
          (array/concat store-args
                        ["-object" (string "memory-backend-memfd,id=mem0,size=" guest-mem-mib "M,share=on")
                         "-chardev" (string "socket,id=chr_ro_store,path=" store-sock)
                         "-device" "vhost-user-fs-pci,chardev=chr_ro_store,tag=kikko_ro_store"]))
        (array/concat store-args
                      ["-drive" (string "file=" (get vm :storeImg) ",if=none,id=drv_store,format=raw,readonly=on")
                       "-device" "virtio-blk-pci,drive=drv_store,serial=kikko-ro-store"]))
      (when (= net-mode "passt")
        (when (or (= passt-bin "") (not (file-exists? passt-bin)))
          (eprint "Error: passt network mode requested for " app-key ", but passt is unavailable.")
          (os/exit 1))
        (def passt-sock (string run-dir "/passt.sock"))
        (rm-quiet! passt-sock)
        (def pa @[passt-bin "-f" "-q" "-4" "--socket" passt-sock])
        (array/concat pa (get vm :passtFwdArgs []))
        (spawn-helper! passt-bin pa helpers)
        (wait-for-sock! passt-sock "passt" helpers)
        (maybe-spawn-mcast!))
      (def qemu-bin (get bins :qemu))
      (def qargv
        @[qemu-bin "-name" (string "kikko-app-vm-" app-key)
          "-machine" machine-spec "-cpu" "host"
          "-smp" (string guest-vcpus) "-m" (string guest-mem-mib "M")
          "-nographic" "-nodefaults"
          "-sandbox" "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
          "-kernel" (get vm :kernel) "-initrd" (get vm :initrd) "-append" cmdline
          "-drive" (string "file=" disk-img ",if=none,id=drv_root,format=raw,cache=writeback,discard=unmap")
          "-device" "virtio-blk-pci,drive=drv_root"])
      (array/concat qargv store-args)
      (array/concat qargv
                    ["-qmp" (string "unix:" qmp-sock ",server=on,wait=off")
                     "-serial" (if serial? "stdio" "none")
                     "-fsdev" (string "local,id=workspace_dev,path=" work-dir ",security_model=mapped-xattr,fmode=0660,dmode=0770")
                     "-device" "virtio-9p-pci,fsdev=workspace_dev,mount_tag=workspace"
                     "-device" "virtio-serial-pci,id=virtio-serial0"
                     "-chardev" (string "socket,id=charconsole0,path=" console-sock ",server=on,wait=off")
                     "-device" "virtconsole,chardev=charconsole0,nr=0,name=org.qemu.console.shell.0"
                     "-device" "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on"])
      (when (file-exists? "/dev/vhost-vsock")
        (array/concat qargv ["-device" (string "vhost-vsock-pci,guest-cid=" (get vm :guestCid))]))
      (array/concat qargv (get vm :shareArgs []))
      (array/concat qargv (get vm :netArgs []))
      (os/exit (sup qemu-bin qargv helpers)))

    "microvm"
    (do
      (var machine-spec "microvm,accel=kvm,acpi=on,pcie=on,pit=off,pic=off,rtc=on")
      (def store-args @[])
      (if (= store-backend "hardlink-virtiofs")
        (do
          (require-closure-ready!)
          (def store-sock (string run-dir "/vfs-ro-store.sock"))
          (rm-quiet! store-sock)
          (spawn-helper! vfs-bin
                         [vfs-bin (string "--socket-path=" store-sock)
                          (string "--shared-dir=" closure-dir)
                          "--readonly" "--sandbox=none" "--cache=always"]
                         helpers)
          (wait-for-sock! store-sock "virtiofsd ro-store" helpers)
          (set machine-spec (string machine-spec ",memory-backend=mem0"))
          (array/concat store-args
                        ["-object" (string "memory-backend-memfd,id=mem0,size=" guest-mem-mib "M,share=on")
                         "-chardev" (string "socket,id=chr_ro_store,path=" store-sock)
                         "-device" "vhost-user-fs-pci,chardev=chr_ro_store,tag=kikko_ro_store"]))
        (array/concat store-args
                      ["-drive" (string "file=" (get vm :storeImg) ",if=none,id=drv_store,format=raw,readonly=on")
                       "-device" "virtio-blk-pci,drive=drv_store,serial=kikko-ro-store"]))
      (when (= net-mode "passt")
        (when (or (= passt-bin "") (not (file-exists? passt-bin)))
          (eprint "Error: passt network mode requested for " app-key ", but passt is unavailable.")
          (os/exit 1))
        (def passt-sock (string run-dir "/passt.sock"))
        (rm-quiet! passt-sock)
        (def pa @[passt-bin "-f" "-q" "-4" "--socket" passt-sock])
        (array/concat pa (get vm :passtFwdArgs []))
        (spawn-helper! passt-bin pa helpers)
        (wait-for-sock! passt-sock "passt" helpers)
        (maybe-spawn-mcast!))
      (def qemu-bin (get bins :qemu))
      (def qargv
        @[qemu-bin "-name" (string "kikko-app-vm-" app-key)
          "-machine" machine-spec "-cpu" "host"
          "-smp" (string guest-vcpus) "-m" (string guest-mem-mib "M")
          "-nographic" "-nodefaults"
          "-sandbox" "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny"
          "-kernel" (get vm :kernel) "-initrd" (get vm :initrd) "-append" cmdline
          "-drive" (string "file=" disk-img ",if=none,id=drv_root,format=raw,cache=writeback,discard=unmap")
          "-device" "virtio-blk-pci,drive=drv_root"])
      (array/concat qargv store-args)
      (array/concat qargv
                    ["-qmp" (string "unix:" qmp-sock ",server=on,wait=off")
                     "-serial" (if serial? "stdio" "none")
                     "-fsdev" (string "local,id=workspace_dev,path=" work-dir ",security_model=mapped-xattr,fmode=0660,dmode=0770")
                     "-device" "virtio-9p-pci,fsdev=workspace_dev,mount_tag=workspace"
                     "-device" "virtio-serial-pci,id=virtio-serial0"
                     "-chardev" (string "socket,id=charconsole0,path=" console-sock ",server=on,wait=off")
                     "-device" "virtconsole,chardev=charconsole0,nr=0,name=org.qemu.console.shell.0"
                     "-device" "virtio-balloon-pci,deflate-on-oom=on,free-page-reporting=on"])
      (when (file-exists? "/dev/vhost-vsock")
        (array/concat qargv ["-device" (string "vhost-vsock-pci,guest-cid=" (get vm :guestCid))]))
      (array/concat qargv (get vm :shareArgs []))
      (array/concat qargv (get vm :netArgs []))
      (os/exit (sup qemu-bin qargv helpers)))

    "cloud-hypervisor"
    (do
      (def ch-bin (get bins :cloudHypervisor ""))
      (when (or (= ch-bin "") (not (file-exists? ch-bin)))
        (eprint "Error: cloud-hypervisor backend requested for " app-key ", but cloud-hypervisor is unavailable.")
        (os/exit 1))
      (def work-sock (string run-dir "/vfs-workspace.sock"))
      (rm-quiet! work-sock)
      (rm-quiet! (string run-dir "/vsock.sock"))
      (spawn-helper! vfs-bin
                     [vfs-bin (string "--socket-path=" work-sock)
                      (string "--shared-dir=" work-dir)
                      "--sandbox=none" "--cache=auto"]
                     helpers)
      (wait-for-sock! work-sock "virtiofsd workspace" helpers)

      (def ch-fs @[(string "tag=workspace,socket=" work-sock ",num_queues=1,queue_size=512")])
      (def ch-disk @[(string "path=" disk-img ",sparse=on")])
      (if (= store-backend "hardlink-virtiofs")
        (do
          (require-closure-ready!)
          (def store-sock (string run-dir "/vfs-ro-store.sock"))
          (rm-quiet! store-sock)
          (spawn-helper! vfs-bin
                         [vfs-bin (string "--socket-path=" store-sock)
                          (string "--shared-dir=" closure-dir)
                          "--readonly" "--sandbox=none" "--cache=always"]
                         helpers)
          (wait-for-sock! store-sock "virtiofsd ro-store" helpers)
          (array/push ch-fs (string "tag=kikko_ro_store,socket=" store-sock ",num_queues=1,queue_size=512")))
        (array/push ch-disk (string "path=" (get vm :storeImg) ",readonly=on,serial=kikko-ro-store")))

      (each sh (get vm :chShares [])
        (def tag (get sh :tag))
        (def mode (get sh :mode "ro"))
        (def host-dir (get sh :hostPath))
        (def ssock (string run-dir "/vfs-" tag ".sock"))
        (rm-quiet! ssock)
        (def va @[vfs-bin (string "--socket-path=" ssock)
                  (string "--shared-dir=" host-dir)
                  "--sandbox=none" "--cache=auto" "--log-level=error"])
        (when (= mode "ro") (array/push va "--readonly"))
        (spawn-helper! vfs-bin va helpers)
        (wait-for-sock! ssock (string "virtiofsd " tag) helpers)
        (array/push ch-fs (string "tag=" tag ",socket=" ssock ",num_queues=1,queue_size=512")))

      (def ch-net @[])
      (when (and (not= net-mode "offline") (not= net-mode "airgap") (not= net-mode "none"))
        (def passt-sock (string run-dir "/passt.sock"))
        (rm-quiet! passt-sock)
        (def pa @[passt-bin "-f" "-q" "-4" "--vhost-user" "--socket" passt-sock])
        (array/concat pa (get vm :passtFwdArgs []))
        (spawn-helper! passt-bin pa helpers)
        (wait-for-sock! passt-sock "passt vhost-user" helpers)
        (maybe-spawn-mcast!)
        (array/concat ch-net ["--net" (string "vhost_user=true,socket=" passt-sock)]))

      (def ch-argv
        @[ch-bin
          "--api-socket" (string "path=" ch-api-sock)
          "--cpus" (string "boot=" guest-vcpus)
          "--memory" (string "size=" guest-mem-mib "M,shared=on")
          "--kernel" (get vm :kernel)
          "--initramfs" (get vm :initrd)
          "--cmdline" cmdline
          "--disk"])
      (array/concat ch-argv ch-disk)
      (array/push ch-argv "--fs")
      (array/concat ch-argv ch-fs)
      (array/concat ch-argv
                    ["--console" (string "socket=" console-sock)
                     "--serial" (if serial? "tty" "off")
                     "--balloon" "size=0M,deflate_on_oom=on,free_page_reporting=on"
                     "--vsock" (string "cid=" (get vm :guestCid) ",socket=" run-dir "/vsock.sock")])
      (array/concat ch-argv ch-net)
      (os/exit (sup ch-bin ch-argv helpers)))

    "crosvm"
    (do
      (def crosvm-bin (get bins :crosvm ""))
      (when (or (= crosvm-bin "") (not (file-exists? crosvm-bin)))
        (eprint "Error: crosvm backend requested for " app-key ", but crosvm is unavailable.")
        (os/exit 1))
      (def hub-bin (get bins :kikkoSerialHub))
      (def crosvm-serial-sock (string run-dir "/crosvm-serial.sock"))
      (rm-quiet! console-sock)
      (rm-quiet! crosvm-serial-sock)
      (spawn-helper! hub-bin [hub-bin crosvm-serial-sock console-sock] helpers)
      (wait-for-sock! crosvm-serial-sock "kikko-serial-hub crosvm" helpers)
      (wait-for-sock! console-sock "kikko-serial-hub console" helpers)

      (def cr-argv
        @[crosvm-bin "run" "--disable-sandbox"
          "--cpus" (string guest-vcpus)
          "--mem" (string guest-mem-mib)
          "--initrd" (get vm :initrd)
          "--params" cmdline
          "--block" (string "path=" disk-img ",sparse=true")
          "--shared-dir" (string work-dir ":workspace:type=fs:cache=auto")
          "--socket" crosvm-sock
          "--vsock" (string "cid=" (get vm :guestCid))])
      (when serial?
        (array/concat cr-argv ["--serial" "type=stdout,hardware=serial,num=1,console=true,earlycon=true"]))
      (array/concat cr-argv
                    ["--serial"
                     (string "type=unix-stream,path=" crosvm-serial-sock
                             ",input-unix-stream=true,hardware=virtio-console,num=1,console=true")])
      (if (= store-backend "hardlink-virtiofs")
        (do
          (require-closure-ready!)
          (array/concat cr-argv ["--shared-dir" (string closure-dir ":kikko_ro_store:type=fs:cache=always")]))
        (array/concat cr-argv ["--block" (string "path=" (get vm :storeImg) ",ro=true,id=kikko-ro-store")]))

      (each sh (get vm :chShares [])
        (def tag (get sh :tag))
        (def mode (get sh :mode "ro"))
        (def host-dir (get sh :hostPath))
        (if (= mode "ro")
          (do
            (when (or (= vfs-bin "") (not (file-exists? vfs-bin)))
              (eprint "Error: Read-only extraShare '" tag "' on crosvm requires virtiofsd (refusing fail-open read-write --shared-dir).")
              (os/exit 1))
            (def ssock (string run-dir "/vfs-" tag ".sock"))
            (rm-quiet! ssock)
            (spawn-helper! vfs-bin
                           [vfs-bin (string "--socket-path=" ssock)
                            (string "--shared-dir=" host-dir)
                            (string "--tag=" tag)
                            "--sandbox=none" "--readonly" "--cache=auto" "--log-level=error"]
                           helpers)
            (wait-for-sock! ssock (string "virtiofsd " tag) helpers)
            (array/concat cr-argv ["--vhost-user" (string "fs,socket=" ssock)]))
          (array/concat cr-argv ["--shared-dir" (string host-dir ":" tag ":type=fs:cache=auto")])))

      (when (= (get vm :guiAccel "waypipe") "crosvm-gpu")
        (def host-wl-relay (string run-dir "/host-wayland.sock"))
        (when-let [wp (sys-fn :wait-path)]
          (wp host-wl-relay :socket 15000))
        (array/concat cr-argv ["--gpu" "context-types=cross-domain:virgl2"])
        (when (socket-exists? host-wl-relay)
          (array/concat cr-argv ["--wayland-sock" host-wl-relay])))

      (when (and (not= net-mode "offline") (not= net-mode "airgap") (not= net-mode "none"))
        (def passt-sock (string run-dir "/passt.sock"))
        (rm-quiet! passt-sock)
        (def pa @[passt-bin "-f" "-q" "-4" "--vhost-user" "--socket" passt-sock])
        (array/concat pa (get vm :passtFwdArgs []))
        (spawn-helper! passt-bin pa helpers)
        (wait-for-sock! passt-sock "passt vhost-user" helpers)
        (maybe-spawn-mcast!)
        (array/concat cr-argv ["--vhost-user" (string "net,socket=" passt-sock)]))

      (array/push cr-argv (get vm :kernel))
      (os/exit (sup crosvm-bin cr-argv helpers)))

    (do
      (eprint "Error: Unsupported hypervisor '" hv "' in " jdn-path)
      (os/exit 1))))

# =============================================================================
# 3. CLOSURE STORE STAGER & GC (`prepare-closure-store` & `gc-closure-stores`)
# =============================================================================

(defn- handle-prepare-closure-store
  [jdn-path]
  (when (or (nil? jdn-path) (= jdn-path "") (not (file-exists? jdn-path)))
    (break 0))
  (def [_ rt] (read-trusted-root-jdn default-runtime-jdn))
  (def [_ vm] (read-trusted-root-jdn jdn-path))
  (when (not= (get vm :storeBackend "squashfs") "hardlink-virtiofs")
    (break 0))

  (def pkey (get vm :profileKey ""))
  (def cpaths (get vm :closurePaths ""))
  (def reginfo (get vm :regInfo ""))
  (when (or (not (valid-profile-key? pkey)) (= cpaths "") (not (regular-file? cpaths)))
    (eprint "Error: Missing or invalid profileKey/closurePaths in " jdn-path)
    (os/exit 1))

  (def closures-root "/nix/.kikko-vm-closures")
  (def closure-dir (string closures-root "/" pkey))
  (def lock-file (string closures-root "/.lock-" pkey))
  (ensure-dir! closures-root)
  (try (os/chmod closures-root 8r755) ([_] nil))

  (def lock-fn (sys-fn :flock-lock))
  (def unlock-fn (sys-fn :flock-unlock))
  (def lfd (when lock-fn (lock-fn lock-file)))
  (when (nil? lfd)
    (eprint "Error: Failed to acquire flock on " lock-file)
    (os/exit 1))
  (defer (unlock-fn lfd)
    (when (regular-file? (string closure-dir "/.ready"))
      (break 0))
    (def stage-dir (string closures-root "/.staging-" pkey "-" (os/getpid)))
    (rm-rf! stage-dir)
    (ensure-dir! stage-dir)
    (try (os/chmod stage-dir 8r755) ([_] nil))
    (def cp-bin (get-in rt [:bins :cp] "cp"))
    (try
      (do
        (when (and (not= reginfo "") (regular-file? reginfo))
          (def reg-dst (string stage-dir "/nix-path-registration"))
          (spit reg-dst (slurp reginfo))
          (try (os/chmod reg-dst 8r444) ([_] nil)))
        (each line (string/split "\n" (slurp cpaths))
          (def sp (string/trim line))
          (when (and (not= sp "") (string/has-prefix? "/nix/store/" sp) (file-exists? sp))
            (def base (string/slice sp 11))
            (def cr (run-cmd [cp-bin "--reflink=auto" "-a" sp (string stage-dir "/" base)]))
            (when (not= (get cr :exit-code) 0)
              (error (string "cp --reflink=auto failed for " sp ": " (get cr :stderr))))))
        (def ready-f (string stage-dir "/.ready"))
        (spit ready-f "")
        (try (os/chmod ready-f 8r444) ([_] nil))
        (rm-rf! closure-dir)
        (os/rename stage-dir closure-dir))
      ([err]
        (rm-rf! stage-dir)
        (eprint "Error: prepare-closure-store failed: " err)
        (os/exit 1))))
  0)

(defn- handle-gc-closure-stores
  []
  (def closures-root "/nix/.kikko-vm-closures")
  (when (not (dir-exists? closures-root)) (break 0))
  (def keep @{})
  (when (file-exists? default-runtime-jdn)
    (def [_ rt] (read-trusted-root-jdn default-runtime-jdn))
    (each k (get rt :activeProfileKeys [])
      (put keep k true)))
  # Preserve profileKey for any still-running previous-generation (`ACTIVE*`) VMs
  (def rbf (sys-fn :read-bounded-file))
  (when (dir-exists? "/run")
    (try
      (each ent (os/dir "/run")
        (when (or (string/has-prefix? "ai-vm-" ent) (string/has-prefix? "kikko-app-" ent))
          (def bj (string "/run/" ent "/booted.jdn"))
          (def raw
            (if rbf
              (rbf bj 262144 true)
              (when (= (path-type bj true) :file)
                (let [st (file-stat bj true)]
                  (when (and st (<= (get st :size 0) 262144)) (slurp bj))))))
          (when raw
            (try
              (let [d (parse-jdn raw)
                    pk (get d :profileKey)]
                (when (valid-profile-key? pk) (put keep pk true)))
              ([_] nil)))))
      ([_] nil)))

  (def kp (sys-fn :kill-pid))
  (each ent (os/dir closures-root)
    (def full (string closures-root "/" ent))
    (cond
      (string/has-prefix? ".staging-" ent)
      (let [parts (string/split "-" ent)
            pid-s (array/peek parts)
            pid (scan-number pid-s)]
        (when (or (nil? pid) (not (number? pid)) (not (and kp (kp pid 0))))
          (rm-rf! full)))

      (string/has-prefix? ".lock-" ent)
      (let [k (string/slice ent 6)]
        (when (not (get keep k))
          (rm-quiet! full)))

      (not (get keep ent))
      (rm-rf! full)))
  0)

# =============================================================================
# 4. DIRECT AF_UNIX GRACEFUL ACPI SHUTDOWN (`--mode=acpi-stop <sandbox|app> <id>`)
# =============================================================================

(defn- handle-acpi-stop
  [kind instance]
  (when (not (valid-instance-name? instance)) (break 0))
  (def run-dir
    (if (= kind "app")
      (string "/run/kikko-app-" instance)
      (string "/run/ai-vm-" instance)))
  (def qmp-sock (string run-dir "/qmp.sock"))
  (def ch-sock (string run-dir "/ch-api.sock"))
  (def cr-sock (string run-dir "/crosvm.sock"))
  (def uconn (sys-fn :unix-connect))
  (def w-all (sys-fn :fd-write-all))
  (def rbound (sys-fn :fd-read-bounded))
  (def rline (sys-fn :fd-read-line))
  (def fclose (sys-fn :fd-close))

  (var sent false)
  (cond
    (and (socket-exists? qmp-sock) uconn w-all fclose)
    (when-let [fd (uconn qmp-sock 2000)]
      (defer (fclose fd)
        # Drain QMP greeting, execute qmp_capabilities + system_powerdown, and await reply lines
        (when rline (rline fd 4096 1500))
        (when (w-all fd "{\"execute\":\"qmp_capabilities\"}\n" false)
          (when rline (rline fd 4096 1500))
          (when (w-all fd "{\"execute\":\"system_powerdown\"}\n" true)
            (when rline (rline fd 4096 1500))
            (set sent true)))))

    (and (socket-exists? ch-sock) uconn w-all fclose)
    (when-let [fd (uconn ch-sock 2000)]
      (defer (fclose fd)
        (when (w-all fd "PUT /api/v1/vm.power-button HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" true)
          (when rbound (rbound fd 4096 2000))
          (set sent true))))

    (socket-exists? cr-sock)
    (do
      (var crosvm-bin "")
      (when (file-exists? default-runtime-jdn)
        (try
          (let [[_ rt] (read-trusted-root-jdn default-runtime-jdn)]
            (set crosvm-bin (get-in rt [:bins :crosvm] "")))
          ([_] nil)))
      (when (and (not= crosvm-bin "") (file-exists? crosvm-bin))
        (def r1 (run-cmd [crosvm-bin "powerbtn" cr-sock]))
        (when (not= (get r1 :exit-code) 0)
          (run-cmd [crosvm-bin "stop" cr-sock]))
        (set sent true))))

  (when (not sent) (break 0))
  (def main-pid (scan-number (or (os/getenv "MAINPID") "")))
  (def kp (sys-fn :kill-pid))
  (for _ 0 50
    (when (and (number? main-pid) (> main-pid 0) kp (not (kp main-pid 0)))
      (break))
    (when (and (not (socket-exists? qmp-sock))
               (not (socket-exists? ch-sock))
               (not (socket-exists? cr-sock)))
      (break))
    (os/sleep 0.5))
  0)

# =============================================================================
# 5. SELF-TEST & MAIN DISPATCH
# =============================================================================

(defn self-test
  []
  (assert (valid-instance-name? "sandbox.alpha") "valid instance rejected")
  (assert (not (valid-instance-name? "../etc")) "path traversal must be rejected")
  (assert (not (valid-instance-name? "-bad")) "leading dash must be rejected")
  (assert (not (valid-instance-name? "a/b")) "slash must be rejected")

  (assert (= (compute-guest-vcpus 16 50) 8) "vcpu 50% of 16 failed")
  (assert (= (compute-guest-vcpus 2 10) 2) "vcpu floor 2 failed")
  (assert (= (compute-guest-vcpus 15 50) 8) "vcpu ceiling rounding failed")

  (assert (= (compute-guest-mem-mib (* 32 1024 1024) 50 4096) 16384) "mem 50% of 32GiB failed")
  (assert (= (compute-guest-mem-mib (* 4 1024 1024) 25 2048) 2048) "mem floor 2048 failed")

  (assert (udp-forwards-port? "53317" "53317") "single UDP port match failed")
  (assert (udp-forwards-port? "1234,53317,9999" "53317") "CSV UDP port match failed")
  (assert (not (udp-forwards-port? "153317" "53317")) "substring UDP port must not match")

  (def cl (build-guest-cmdline
            {:id "dev.rust" :role "rust" :toplevel "/nix/store/x-sys"
             :vsockPort 10123 :audioPort 110123 :fido2Port 210123 :clipPort 310123
             :serialConsole false :fwdTcp "8080" :fwdUdp "53317"}
            {:disableIpv6 true}
            false))
  (assert (truthy? (string/find "root=fstab init=/nix/store/x-sys/init" cl)) "root=fstab systemd Stage-1 cmdline missing")
  (assert (truthy? (string/find "quiet loglevel=0 ipv6.disable=1" cl)) "no-serial + ipv6.disable=1 cmdline failed")
  (assert (truthy? (string/find "kikko.vm_id=dev.rust" cl)) "vm_id cmdline failed")
  (assert (truthy? (string/find "kikko.fwd_udp=53317" cl)) "fwd_udp cmdline failed")

  (each bad ["" "(+ 1 2)" "{:a sym}" "{:a 1} {:b 2}"]
    (assert (= (try (do (parse-jdn bad) :ok) ([_] :err)) :err)
            (string "parse-jdn failed to reject: " bad)))

  (print "kikko-vm-launch self-test ok")
  0)

(defn main
  [& raw-args]
  (when (= (get raw-args 1) "--self-test")
    (break (self-test)))
  (def argv0 (or (get raw-args 0) "start-ai-vm-instance"))
  (def generic? (or (string/has-suffix? "kikko-vm-cli" argv0)
                    (string/has-suffix? "kikko-vm-launch.janet" argv0)))
  (var mode
    (cond
      (string/has-suffix? "start-kikko-app-vm-instance" argv0) "start-app-vm"
      (string/has-suffix? "kikko-prepare-vm-closure-store" argv0) "prepare-closure-store"
      (string/has-suffix? "kikko-gc-vm-closure-stores" argv0) "gc-closure-stores"
      (string/has-suffix? "kikko-acpi-stop" argv0) "acpi-stop"
      "start-ai-vm"))
  (var start-idx 1)
  (when (and generic? (>= (length raw-args) 2) (string/has-prefix? "--mode=" (get raw-args 1)))
    (set mode (string/slice (get raw-args 1) 7))
    (set start-idx 2))
  (def clean (array/slice raw-args start-idx))
  (case mode
    "start-ai-vm"           (handle-start-ai-vm (or (get clean 0) ""))
    "start-app-vm"          (handle-start-app-vm (or (get clean 0) ""))
    "prepare-closure-store" (handle-prepare-closure-store (get clean 0))
    "gc-closure-stores"     (handle-gc-closure-stores)
    "acpi-stop"             (handle-acpi-stop (or (get clean 0) "sandbox") (or (get clean 1) ""))
    (do
      (eprint "kikko-vm-launch: unknown mode '" mode "'")
      (os/exit 2))))
