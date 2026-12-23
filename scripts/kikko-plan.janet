#!/usr/bin/env janet
# scripts/kikko-plan.janet
# =============================================================================
# Kikko Stage-1 Unprivileged Monolithic TUI / CLI Planner (Option B — North Star)
# =============================================================================
# Architectural contract ("Plan -> Inspect -> Dumb Execute -> Disappear"):
#   Stage 1 (this tool, unprivileged): reads `lib/storage.nix` + `lib/disko-builder.nix`
#     + `bricks/appliances.nix`, resolves profiles, `implies`/`conflicts`,
#     `crossBrickRules`, `containedApps`, and Day-2 toggles, then emits flat
#     self-owned NixOS files (`flake.nix`, `disko.nix`, `configuration.nix`,
#     `kikko-options.nix`, verbatim vendored `./bricks/*.nix`, `RECOVERY.md`,
#     `PLAN-SUMMARY.txt`) plus a short, linear, readable `./run-install.sh`
#     (and optional `./run-hydrate.sh` in two-phase mode) into a staging dir.
#     NEVER opens `/dev/*`, NEVER runs `disko`/`cryptsetup`/`nixos-install`.
#   Stage 2 (human): runs `kikko-plan.janet verify <dir>` / `find <dir> -ls`,
#     reads `run-install.sh`, `disko.nix`, `configuration.nix`, and `kikko-options.nix`.
#   Stage 3 (operator): runs `sudo <dir>/run-install.sh`; TUI never lands on disk.
#
# Designed 1:1 against pure-JSON contracts (`flake.lib.planContract` &
# `flake.lib.mkDiskoLayout`) for clean future replacement by KikkoScript (`kk`).
# =============================================================================

(import ./lib/common :as common)
(import ./lib/json :as json)
(import ./lib/policy :as policy)

(defn- mkdir-p
  [dir]
  (var acc (if (string/has-prefix? "/" dir) "" "."))
  (each part (string/split "/" dir)
    (when (> (length part) 0)
      (set acc (if (= acc "") (string "/" part) (string acc "/" part)))
      (when (not (common/dir-exists? acc))
        (os/mkdir acc)))))

(defn- rm-rf
  [p]
  (when-let [st (os/lstat p)]
    (if (= (get st :mode) :directory)
      (do
        (each e (os/dir p) (rm-rf (common/path-join p e)))
        (os/rmdir p))
      (os/rm p))))

(defn- opt-get
  "Return dict[k], treating both Janet nil and decoded JSON :null as absent."
  [dict k &opt defv]
  (if (nil? dict)
    defv
    (let [v (get dict k)]
      (if (or (nil? v) (= v :null)) defv v))))

(defn- present-key?
  "True when dict has key k with a non-nil, non-:null value."
  [dict k]
  (and (not (nil? dict))
       (has-key? dict k)
       (let [v (get dict k)]
         (and (not (nil? v)) (not= v :null)))))

(defn- nix-eval-json
  [repo-root expr &opt argstrs]
  (def argv (array/concat @["nix-instantiate"] (common/nix-store-args) @["--eval" "--strict" "--json"]))
  (when argstrs
    (each [k v] argstrs
      (array/push argv "--argstr" k v)))
  (array/push argv "-E" expr)
  (def r (common/run-proc argv :cwd repo-root))
  (when (not= (get r :exit-code) 0)
    (error (string "nix-instantiate failed:\n" (get r :stderr))))
  (json/decode (get r :stdout)))

(defn- load-catalog
  [repo-root]
  (nix-eval-json repo-root "import ./bricks/appliances.nix"))

(defn- compile-disko-layout
  [repo-root storage-spec zfs-host-id zram-swap &opt ephemeral-root]
  (def spec-json (json/encode storage-spec))
  (def expr
    (string "{ specJson, zfsHostId, zramSwap, ephemeralRoot }: "
            "let lib = import ./tests/mini-lib.nix; "
            "b = import ./lib/disko-builder.nix { inherit lib; }; "
            "in b.mkDiskoLayout { storage = builtins.fromJSON specJson; "
            "inherit zfsHostId; zramSwap = zramSwap == \"true\"; "
            "ephemeralRoot = ephemeralRoot == \"true\"; }"))
  (nix-eval-json repo-root expr
                 [["specJson" spec-json]
                  ["zfsHostId" (or zfs-host-id "")]
                  ["zramSwap" (if zram-swap "true" "false")]
                  ["ephemeralRoot" (if ephemeral-root "true" "false")]]))

(def- hostname-peg   (peg/compile '(* (+ (range "az") (range "09")) (any (+ (range "az") (range "09") "-")) -1)))
(def- username-peg   (peg/compile '(* (+ (range "az") "_") (any (+ (range "az") (range "09") (set "_-"))) -1)))
(def- tz-peg         (peg/compile '(* (some (+ (range "az") (range "AZ") (range "09") (set "_+.-")))
                                      (any (* "/" (some (+ (range "az") (range "AZ") (range "09") (set "_+.-"))))) -1)))
(def- locale-peg     (peg/compile '(* (some (+ (range "az") (range "AZ") (range "09") (set "_@.-"))) -1)))
(def- url-peg        (peg/compile '(* (some (+ (range "az") (range "AZ") (range "09") (set "_.:/+-?=&"))) -1)))
(def- hex8-peg       (peg/compile '(* (repeat 8 (+ (range "09") (range "af"))) -1)))
(def- bare-ident-peg (peg/compile '(* (+ (range "az") (range "AZ") "_") (any (+ (range "az") (range "AZ") (range "09") (set "_-"))) -1)))

(def- reserved-zfs-host-ids {"8425e349" true "a1b2c3d4" true "00000000" true})
(def- reserved-usernames
  {"root" true "nobody" true "sftp" true "greeter" true "dnscrypt-proxy" true
   "kikko-fido2" true "kikko-uhid" true "kikko-win" true "messagebus" true
   "dbus" true "seatd" true "sshd" true "chrony" true})
(def- valid-display-managers {"none" true "tuigreet" true "ly" true "agreety" true})

(defn- valid-hostname?
  [s]
  (and (string? s) (> (length s) 0) (<= (length s) 63)
       (not (string/has-suffix? "-" s))
       (not (nil? (peg/match hostname-peg s)))))

(defn- valid-username?
  [s]
  (and (string? s) (> (length s) 0) (<= (length s) 32)
       (not (get reserved-usernames s))
       (not (string/has-prefix? "nixbld" s))
       (not (string/has-prefix? "kikko-vm-" s))
       (not (string/has-prefix? "kikko-wp-" s))
       (not (nil? (peg/match username-peg s)))))

(defn- valid-system?
  [s]
  (or (= s "x86_64-linux") (= s "aarch64-linux")))

(defn- valid-timezone?
  [s]
  (and (string? s) (> (length s) 0) (<= (length s) 128)
       (not (string/find ".." s))
       (not (nil? (peg/match tz-peg s)))))

(defn- valid-locale?
  [s]
  (and (string? s) (> (length s) 0) (<= (length s) 64)
       (not (nil? (peg/match locale-peg s)))))

(defn- valid-kikko-url?
  [s]
  (and (string? s) (> (length s) 0) (<= (length s) 256)
       (not (string/find "${" s))
       (not (nil? (peg/match url-peg s)))))

(defn- valid-zfs-host-id?
  [s]
  (and (string? s)
       (let [lo (string/ascii-lower s)]
         (and (not (get reserved-zfs-host-ids lo))
              (not (nil? (peg/match hex8-peg lo)))))))

(defn- random-zfs-host-id
  "Generate a fresh non-reserved 8-hex ZFS hostId from /dev/urandom."
  []
  (var hid "")
  (var attempts 0)
  (while (and (not (valid-zfs-host-id? hid)) (< attempts 16))
    (++ attempts)
    (with [f (file/open "/dev/urandom" :rb)]
      (def raw (file/read f 4))
      (when (and raw (= (length raw) 4))
        (set hid (string/format "%02x%02x%02x%02x"
                                (get raw 0) (get raw 1) (get raw 2) (get raw 3))))))
  (when (not (valid-zfs-host-id? hid))
    (error "failed to generate valid random 8-hex ZFS hostId from /dev/urandom"))
  hid)

(defn- nix-str
  "Encode a string as a Nix double-quoted string literal, escaping `${` to prevent interpolation."
  [s]
  (string/replace-all "${" "\\${" (json/encode s)))

(defn- format-nix-val
  [v]
  (cond
    (boolean? v) (if v "true" "false")
    (number? v)  (string v)
    (string? v)  (nix-str v)
    (indexed? v) (if (= (length v) 0) "[ ]" (string "[ " (string/join (map format-nix-val v) " ") " ]"))
    (or (nil? v) (= v :null)) "null"
    (error (string "unsupported Nix literal value: " v))))

(defn- format-pkg-ref
  [pkg-name]
  (if (truthy? (peg/match bare-ident-peg pkg-name))
    (string "p." pkg-name)
    (string "p." (nix-str pkg-name))))

(def- lexical-abs-path policy/lexical-abs-path)

(defn- reject-symlink-ancestors
  "Resolve `path` lexically to an absolute path and verify NO ancestor or target component is a symlink."
  [path]
  (policy/reject-symlink-ancestors path "staging path"))

(defn- build-vendored-flake-lock
  "Seed a minimal pinned flake.lock (nixpkgs + disko) from Kikko's tested lockfile for zero-inputs.kikko builds."
  [repo-root]
  (def lock-src (common/path-join repo-root "flake.lock"))
  (when (common/file-exists? lock-src)
    (def parsed (json/decode (slurp lock-src)))
    (def nodes (get parsed "nodes"))
    (when (and (dictionary? nodes) (get nodes "nixpkgs") (get nodes "disko"))
      {"nodes"   {"disko"   (get nodes "disko")
                  "nixpkgs" (get nodes "nixpkgs")
                  "root"    {"inputs" {"disko" "disko" "nixpkgs" "nixpkgs"}}}
       "root"    "root"
       "version" 7})))

(defn- make-secure-staging-dir
  [host-name]
  (def base
    (or (let [rt (os/getenv "XDG_RUNTIME_DIR")]
          (when (and rt (> (length rt) 0) (common/dir-exists? rt)) rt))
        (let [hm (os/getenv "HOME")]
          (when (and hm (> (length hm) 0) (common/dir-exists? hm)) hm))
        "/tmp"))
  (def tmpl (common/path-join base (string "kikko-plan-" host-name "-XXXXXX")))
  (def r (common/run-proc ["mktemp" "-d" tmpl]))
  (when (not= (get r :exit-code) 0)
    (error (string "mktemp -d failed for staging dir: " (get r :stderr))))
  (def d (string/trim (get r :stdout)))
  (os/chmod d 8r700)
  d)

(defn- sh-sq
  "Single-quote a string safely for POSIX sh / bash."
  [s]
  (string "'" (string/replace-all "'" "'\\''" s) "'"))

# First-class North Star profile lanes (+ direct lookup of any catalog appliance).
(def- builtin-profiles
  {"tty-hardened"
   {:description "Blessed path (Voidvault lane): trust-minimized, afternoon-scannable hardened encrypted Linux TTY for servers or disposable physical AI boxes (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables; zero GUI, zero inputs.kikko)."
    :bricks @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"]
    :containedApps @[]
    :defaultBootstrapMode "single-phase"}

   "personal-desktop"
   {:description "Blessed personal laptop lane: hardened Polkit-free Wayland laptop (Hyprland + seatd + iwd Wi-Fi + encrypted DNS/firewall; zero VMs, zero inputs.kikko)."
    :bricks @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"
              "wifi-iwd-impala" "desktop-hyprland-seatd"]
    :containedApps @[]
    :defaultBootstrapMode "single-phase"}

   "hyprland-vms"
   {:description "Higher-TCB single-machine consolidation option (NOT recommended when physical machine isolation is feasible): Polkit-free Hyprland + seatd + Wi-Fi + KVM/Wayland App VMs (depends on inputs.kikko & ~15k LOC of AI-generated Rust/unsafe Wayland+FIDO2 FFI)."
    :bricks @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"
              "wifi-iwd-impala" "desktop-hyprland-seatd"
              "vm-isolated-host" "vm-gui-wayland" "vm-patch-airlock" "vm-app-guests"]
    :containedApps @["firefox" "dev-sandbox"]
    :defaultBootstrapMode "two-phase"}})

(defn- resolve-profile
  [cat profile-name]
  (cond
    (or (nil? profile-name) (= profile-name :null)) nil
    (get builtin-profiles profile-name) (get builtin-profiles profile-name)
    (get-in cat ["appliances" profile-name])
    (let [a (get-in cat ["appliances" profile-name])]
      {:description (get a "description")
       :bricks (or (get a "bricks") @[])
       :containedApps (or (get a "defaultContainedApps") @[])
       :whenBrickEnabled (or (get a "whenBrickEnabled") {})
       :defaultBootstrapMode (if (> (length (or (get a "isolationBricks") @[])) 0) "two-phase" "single-phase")})
    (error (string "unknown profile/appliance '" profile-name "' (expected tty-hardened, hyprland-vms, or catalog appliance)"))))

(defn- resolve-bricks-and-apps
  [cat raw-bricks raw-extra raw-apps]
  (def selected @[])
  (def seen @{})
  (defn add-brick [bname]
    (when (not (get seen bname))
      (def bmeta (or (get-in cat ["bricks" bname])
                     (error (string "unknown brick in plan: " bname))))
      (each dep (or (get bmeta "implies") @[])
        (add-brick dep))
      (put seen bname true)
      (array/push selected bname)))
  (each b raw-bricks (add-brick b))
  (each b raw-extra (add-brick b))
  (def apps @[])
  (def app-seen @{})
  (each a raw-apps
    (when (not (get app-seen a))
      (when (nil? (get-in cat ["isolation" "containedApps" a]))
        (error (string "unknown containedApp in plan: " a)))
      (put app-seen a true)
      (array/push apps a)))
  (when (> (length apps) 0)
    (add-brick "vm-app-guests"))
  # Fail closed on declared brick conflicts.
  (each b selected
    (each c (or (get-in cat ["bricks" b "conflicts"]) @[])
      (when (get seen c)
        (error (string "brick conflict: '" b "' conflicts with '" c "'")))))
  {:bricks selected :seen seen :apps apps})

(defn- normalize-toggles
  [raw-toggles &opt seen]
  (def t (if (or (nil? raw-toggles) (= raw-toggles :null)) {} raw-toggles))
  (when (not (dictionary? t))
    (error "toggles must be a JSON object"))
  (def allowed-keys
    {"disableIpv6" true "blockDirectDns" true "randomizeMac" true
     "sshAutoStart" true "sshOpenPort22" true "displayManager" true
     "enableXwayland" true "blockVmLanEgress" true "etcMutable" true})
  (each k (keys t)
    (when (not (get allowed-keys k))
      (error (string "unknown toggle key in plan: " k))))
  (def explicit @{})
  (defn get-bool [k defv]
    (if (present-key? t k)
      (let [v (get t k)]
        (when (not (boolean? v)) (error (string "toggle '" k "' must be a boolean")))
        (put explicit k true)
        v)
      defv))
  (def s (or seen {}))
  (def dm-default (if (truthy? (get s "vm-sys-gui")) "tuigreet" "none"))
  (def dm
    (if (present-key? t "displayManager")
      (let [v (get t "displayManager")]
        (put explicit "displayManager" true)
        v)
      dm-default))
  (when (not (get valid-display-managers dm))
    (error (string "invalid toggles.displayManager '" dm "' (expected none, tuigreet, ly, or agreety)")))
  (def vals
    @{"disableIpv6"      (get-bool "disableIpv6" true)
      "blockDirectDns"   (get-bool "blockDirectDns" true)
      "randomizeMac"     (get-bool "randomizeMac" true)
      "sshAutoStart"     (get-bool "sshAutoStart" false)
      "sshOpenPort22"    (get-bool "sshOpenPort22" false)
      "displayManager"   dm
      "enableXwayland"   (get-bool "enableXwayland" false)
      "blockVmLanEgress" (get-bool "blockVmLanEgress" true)
      "etcMutable"       (get-bool "etcMutable" false)})
  (when seen
    (def has-ipv6  (or (get s "net-dnscrypt-nftables") (get s "wifi-iwd-impala")
                       (get s "ssh-sftp-airlock") (get s "kernel-hardened")
                       (get s "vm-isolated-host") (get s "vm-app-guests")))
    (def has-net   (truthy? (get s "net-dnscrypt-nftables")))
    (def has-wifi  (truthy? (get s "wifi-iwd-impala")))
    (def has-ssh   (truthy? (get s "ssh-sftp-airlock")))
    (def has-desk  (truthy? (get s "desktop-hyprland-seatd")))
    (def has-sysg  (truthy? (get s "vm-sys-gui")))
    (def has-vm    (truthy? (get s "vm-isolated-host")))
    (def has-etcov (truthy? (get s "etc-overlay-audit")))
    (when (and (get explicit "disableIpv6") (not has-ipv6))
      (error "toggles.disableIpv6 was explicitly set, but no IPv6-managed brick is selected"))
    (when (and (get explicit "blockDirectDns") (not has-net))
      (error "toggles.blockDirectDns requires brick 'net-dnscrypt-nftables'"))
    (when (and (get explicit "randomizeMac") (not (or has-net has-wifi)))
      (error "toggles.randomizeMac requires 'net-dnscrypt-nftables' or 'wifi-iwd-impala'"))
    (when (and (get explicit "sshAutoStart") (not has-ssh))
      (error "toggles.sshAutoStart requires brick 'ssh-sftp-airlock'"))
    (when (and (get explicit "sshOpenPort22") (not (and has-ssh has-net)))
      (error "toggles.sshOpenPort22 requires both 'ssh-sftp-airlock' and 'net-dnscrypt-nftables'"))
    (when (and (get explicit "displayManager") (not (or has-desk has-sysg)))
      (error "toggles.displayManager requires 'desktop-hyprland-seatd' or 'vm-sys-gui'"))
    (when (and (get explicit "enableXwayland") (not has-desk))
      (error "toggles.enableXwayland requires brick 'desktop-hyprland-seatd'"))
    (when (and (get explicit "blockVmLanEgress") (not has-vm))
      (error "toggles.blockVmLanEgress requires brick 'vm-isolated-host'"))
    (when (and (get explicit "etcMutable") (not has-etcov))
      (error "toggles.etcMutable requires brick 'etc-overlay-audit'")))
  vals)

(defn- split-option-path
  "Split 'kikko.bricks.<camel>.<key>' into [<camel> <key>]."
  [opt-path]
  (def parts (string/split "." opt-path))
  (when (or (< (length parts) 4)
            (not= (get parts 0) "kikko")
            (not= (get parts 1) "bricks"))
    (error (string "unexpected brick option path in crossBrickRules: " opt-path)))
  [(get parts 2) (string/join (array/slice parts 3) ".")])

(defn- compute-cross-brick-overrides
  "Evaluate catalog crossBrickRules + appliance whenBrickEnabled into {camelRoot -> {key -> val}}."
  [cat seen profile-meta plan]
  (def ovs @{})
  (defn set-ov [opt-path val]
    (def [camel k] (split-option-path opt-path))
    (when (nil? (get ovs camel)) (put ovs camel @{}))
    (put (get ovs camel) k val))
  # 1. Catalog crossBrickRules (`whenAll` and `alignDisko`)
  (each rule (or (get cat "crossBrickRules") @[])
    (when-let [req (get rule "whenAll")]
      (when (all |(truthy? (get seen $)) req)
        (each [opt-path val] (pairs (or (get rule "set") {}))
          (set-ov opt-path val))))
    (when-let [wb (get rule "whenBrick")]
      (when (get seen wb)
        (when-let [ad (get rule "alignDisko")]
          (when-let [fs-opt (get ad "filesystemOption")]
            (set-ov fs-opt (get plan "filesystem")))
          (when-let [lvm-opt (get ad "enableLvmOption")]
            (set-ov lvm-opt (truthy? (get-in plan ["lvm" "enable"]))))))))
  # 2. Appliance/profile whenBrickEnabled
  (when profile-meta
    (each [bname opts] (pairs (or (get profile-meta :whenBrickEnabled) {}))
      (when (get seen bname)
        (each [opt-path val] (pairs opts)
          (set-ov opt-path val)))))
  ovs)

(defn- render-recovery-md
  [spec layout]
  (def plan (get layout "storagePlan"))
  (def rec  (get layout "recovery"))
  (def buf  @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# Offline LiveUSB Recovery Guide (" (get spec "hostName") ")")
  (w "")
  (when-let [prof (get spec "profile")]
    (w "- **Profile**: `" prof "`"))
  (w "- **Filesystem**: `" (get plan "filesystem") "`"
     (if (get-in plan ["lvm" "enable"])
       (if (get-in plan ["lvm" "thinPool"]) " (dm-thin LVM)" " (linear LVM)")
       ""))
  (w "- **Encryption**: `" (get rec "encryption") "`")
  (w "- **Bootloader**: `" (get-in plan ["boot" "loader"]) "` (`" (get-in plan ["boot" "layout"]) "`)")
  (when (truthy? (get plan "usesSeparateBootDisk"))
    (w "- **Boot Disk**: `" (get plan "bootDisk") "`"
       (if (truthy? (get plan "detachedHeader")) " (hosts detached LUKS header `/kikko-root-luks.hdr`)" "")))
  (w "- **Bootstrap Mode**: `" (get spec "bootstrapMode") "`")
  (w "- **Selected Bricks**: `" (if (> (length (get spec "bricks")) 0) (string/join (get spec "bricks") "`, `") "none (bare)") "`")
  (when (> (length (get spec "containedApps")) 0)
    (w "- **Contained App VMs**: `" (string/join (get spec "containedApps") "`, `") "`"))
  (when-let [acks (get spec "acceptedDowngrades")]
    (when (> (length acks) 0)
      (w "- **Accepted `securityPolicy` Downgrades**: `" (string/join acks "`, `") "`")))
  (when-let [pkgs (get rec "liveUsbPackages")]
    (when (> (length pkgs) 0)
      (w "- **LiveUSB Tools Required**: `" (string/join pkgs "`, `") "`")))
  (w "")
  (w "## 1. Preflight (Zero Internet)")
  (w "```bash")
  (each s (get rec "preflightSteps") (w s))
  (w "```")
  (w "")
  (w "## 2. Unlock Storage")
  (w "```bash")
  (each s (get rec "unlockSteps") (w s))
  (w "```")
  (when-let [esc (get rec "bootEscapeHatch")]
    (w "")
    (w "> **Boot Escape Hatch**: " esc))
  (when-let [rep (get rec "repairHint")]
    (w "")
    (w "> **Filesystem Check Hint**: `" rep "`"))
  (w "")
  (w "## 3. Mount Target Under `/mnt`")
  (w "```bash")
  (def mounts (get rec "mounts"))
  (def root-m (first mounts))
  (def root-opts (get root-m "options"))
  (if (and root-opts (> (length root-opts) 0))
    (w "sudo mount -t " (get root-m "fsType") " -o " (string/join root-opts ",")
       " " (get root-m "device") " " (get root-m "target"))
    (w "sudo mount -t " (get root-m "fsType") " " (get root-m "device") " " (get root-m "target")))
  (each s (or (get rec "preMountSteps") @[]) (w s))
  (for i 1 (length mounts)
    (def m (get mounts i))
    (def m-opts (get m "options"))
    (if (and m-opts (> (length m-opts) 0))
      (w "sudo mount -t " (get m "fsType") " -o " (string/join m-opts ",")
         " " (get m "device") " " (get m "target"))
      (w "sudo mount -t " (get m "fsType") " " (get m "device") " " (get m "target"))))
  (w (get rec "verifyMountCmd"))
  (w (get rec "enterCmd"))
  (w "```")
  (w "")
  (w "## 4. Locked Disko Fallback (Online / Cached)")
  (w "```bash")
  (w (get rec "diskoMountCmd"))
  (w "```")
  (w "")
  (w "## 5. Clean Teardown Before Reboot")
  (w "```bash")
  (each s (get rec "teardownSteps") (w s))
  (w "```")
  (w "")
  (w "## 6. Day-2 Feature Toggles & Stock-CLI Integrity Verification")
  (w "```bash")
  (w "# Flip any Day-2 feature gate (e.g. disableIpv6, displayManager, sshAutoStart) in /etc/nixos/kikko-options.nix:")
  (w "sudo vim /etc/nixos/kikko-options.nix && sudo nixos-rebuild switch --flake path:/etc/nixos#" (get spec "hostName"))
  (w "# Verify installed /etc/nixos files (incl. BOOT.sha256 & PERSIST-STATIC.mtree) with stock coreutils:")
  (w "(cd /etc/nixos && sha256sum -c --strict SHA256SUMS)")
  (w "# After an intentional Day-2 edit (or sbctl Secure Boot key enrollment), refresh BOOT.sha256 & SHA256SUMS:")
  (w "(cd /boot && LC_ALL=C find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sed 's|  \\./|  |' | sudo tee /etc/nixos/BOOT.sha256 >/dev/null)")
  (w "(cd /etc/nixos && LC_ALL=C find . -maxdepth 2 -type f ! -path './.git/*' ! -name 'SHA256SUMS*' ! -name 'run-hydrate.sh' -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sed 's|  \\./|  |' | sudo tee SHA256SUMS >/dev/null)")
  (w "# Verify active Nix closure contents against /nix/store hashes:")
  (w "sudo nix-store --verify --check-contents")
  (w "```")
  (string buf))

(defn- render-configuration-nix
  [spec plan needs-pw-file? pw-file-path]
  (def boot-cfg      (or (get plan "boot") {}))
  (def lim-cfg       (or (get boot-cfg "limine") {}))
  (def is-limine     (= (get boot-cfg "loader") "limine"))
  (def limine-sb     (and is-limine (truthy? (get lim-cfg "secureBoot"))))
  (def limine-enroll (and is-limine (truthy? (get lim-cfg "enrollConfig"))))
  (def limine-bios   (and is-limine (truthy? (get lim-cfg "biosSupport"))))
  (def limine-edit   (and is-limine (truthy? (get lim-cfg "enableEditor"))))
  (def limine-val    (if (has-key? lim-cfg "validateChecksums") (truthy? (get lim-cfg "validateChecksums")) true))
  (def limine-panic  (if (has-key? lim-cfg "panicOnChecksumMismatch") (truthy? (get lim-cfg "panicOnChecksumMismatch")) true))
  (def max-gens      (or (get lim-cfg "maxGenerations") (get boot-cfg "configurationLimit") 10))
  (def efi-mp        (or (get boot-cfg "efiMountPoint") (if is-limine "/boot" "/boot/efi")))
  (def boot-enc      (get boot-cfg "encryption"))
  (def has-grub-luks (or (= boot-enc "grub-luks1") (= boot-enc "grub-luks2")))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# configuration.nix — Generated by kikko-plan (plain NixOS; zero kikkoVars)")
  (w "{ lib, pkgs, ... }:")
  (w "let")
  (w "  # --- config.h ---")
  (w "  hostName              = " (nix-str (get spec "hostName")) ";")
  (w "  timeZone              = " (nix-str (get spec "timeZone")) ";")
  (w "  locale                = " (nix-str (get spec "locale")) ";")
  (w "  user                  = " (nix-str (get spec "user")) ";")
  (w "  hashedPasswordFile    = " (nix-str (if needs-pw-file? pw-file-path "")) ";")
  (w "  stateVersion          = \"26.05\";")
  (w "  includeHardwareConfig = false; # Flipped to true by run-install.sh after nixos-generate-config")
  (w "  # --- /config.h ---")
  (w "in")
  (w "{")
  (w "  imports = lib.optional includeHardwareConfig ./hardware-configuration.nix;")
  (w "")
  (w "  networking.hostName = hostName;")
  (w "  time.timeZone       = timeZone;")
  (w "  i18n.defaultLocale  = locale;")
  (w "")
  (w "  boot.kernelPackages                  = lib.mkDefault pkgs.linuxPackages_6_18;")
  (w "  boot.initrd.systemd.enable           = lib.mkDefault true;")
  (w "  boot.loader.efi.canTouchEfiVariables = lib.mkDefault true;")
  (w "  boot.loader.efi.efiSysMountPoint     = lib.mkDefault " (nix-str efi-mp) ";")
  (if is-limine
    (do
      (w "  boot.loader.limine = {")
      (w "    enable                  = lib.mkDefault true;")
      (w "    efiSupport              = lib.mkDefault true;")
      (w "    biosSupport             = lib.mkDefault " (if limine-bios "true" "false") ";")
      (w "    enableEditor            = lib.mkDefault " (if limine-edit "true" "false") ";")
      (w "    validateChecksums       = lib.mkDefault " (if limine-val "true" "false") ";")
      (w "    panicOnChecksumMismatch = lib.mkDefault " (if limine-panic "true" "false") ";")
      (w "    enrollConfig            = lib.mkDefault " (if limine-enroll "true" "false") ";")
      (when limine-sb
        (w "    secureBoot.enable       = lib.mkDefault true;"))
      (w "    maxGenerations          = lib.mkDefault " (string max-gens) ";")
      (w "  };"))
    (do
      (w "  boot.loader.grub = {")
      (w "    enable             = lib.mkDefault true;")
      (w "    efiSupport         = lib.mkDefault true;")
      (w "    device             = lib.mkDefault \"nodev\";")
      (when has-grub-luks
        (w "    enableCryptodisk   = lib.mkDefault true;"))
      (w "    configurationLimit = lib.mkDefault " (string max-gens) ";")
      (w "  };")))
  (w "")
  (w "  nix.settings.experimental-features = [ \"nix-command\" \"flakes\" ];")
  (w "  services.openssh.enable            = lib.mkDefault false;")
  (when needs-pw-file?
    (w "  users.mutableUsers                 = lib.mkDefault false;"))
  (w "")
  (w "  users.users.${user} = {")
  (w "    isNormalUser = true;")
  (w "    extraGroups  = [ \"wheel\" ];")
  (w "  } // lib.optionalAttrs (hashedPasswordFile != \"\") {")
  (w "    inherit hashedPasswordFile;")
  (w "  };")
  (w "")
  (w "  environment.systemPackages = with pkgs; [")
  (w "    git")
  (w "    vim")
  (when limine-sb
    (w "    sbctl"))
  (w "  ];")
  (w "")
  (w "  system.stateVersion = stateVersion;")
  (w "}")
  (string buf))

(defn- render-kikko-options-nix
  [spec catalog plan seen cross-ovs]
  (def user-name (get spec "user"))
  (def sel       (get spec "bricks"))
  (def apps      (get spec "containedApps"))
  (def t         (get spec "toggles"))
  (def fs        (get plan "filesystem"))
  (def has-net   (truthy? (get seen "net-dnscrypt-nftables")))
  (def has-wifi  (truthy? (get seen "wifi-iwd-impala")))
  (def has-ssh   (truthy? (get seen "ssh-sftp-airlock")))
  (def has-kern  (truthy? (get seen "kernel-hardened")))
  (def has-desk  (truthy? (get seen "desktop-hyprland-seatd")))
  (def has-sysg  (truthy? (get seen "vm-sys-gui")))
  (def has-vm    (truthy? (get seen "vm-isolated-host")))
  (def has-appvm (truthy? (get seen "vm-app-guests")))
  (def has-etcov (truthy? (get seen "etc-overlay-audit")))
  (def has-ipv6  (or has-net has-wifi has-ssh has-kern has-vm has-appvm))
  (def two-phase? (= (get spec "bootstrapMode") "two-phase"))
  (def needs-lib? (or two-phase? (and has-net has-ssh)))
  (def ind        (if two-phase? "        " "      "))

  # Compute per-brick option blocks first so `bare` / zero-block plans emit minimal Nix with zero unused bindings.
  (def blocks @[])
  (each b sel
    (def bmeta (get-in catalog ["bricks" b]))
    (def root  (get bmeta "optionRoot"))
    (def camel (last (string/split "." root)))
    (def uk    (get bmeta "userKnob"))
    (def ovs   (or (get cross-ovs camel) @{}))
    (def lines @[])
    (def written-keys @{})
    (defn a [& xs] (array/push lines (string ;xs)))
    (defn mark [& ks] (each k ks (put written-keys k true)))

    (when (and uk (not= uk :null))
      (mark uk)
      (a ind uk " = [ " (nix-str user-name) " ];"))
    (case b
      "net-dnscrypt-nftables"
      (do
        (mark "disableIpv6" "blockDirectDns" "randomizeEtherMac")
        (a ind "inherit disableIpv6 blockDirectDns;")
        (a ind "randomizeEtherMac = randomizeMac;")
        (when has-ssh
          (mark "allowedTcpPorts")
          (a ind "allowedTcpPorts = lib.optional sshOpenPort22 22;")))
      "wifi-iwd-impala"
      (do
        (mark "disableIpv6" "randomizeMac")
        (a ind "inherit disableIpv6 randomizeMac;"))
      "ssh-sftp-airlock"
      (do
        (mark "disableIpv6" "autoStart")
        (a ind "inherit disableIpv6;")
        (a ind "autoStart = sshAutoStart;"))
      "kernel-hardened"
      (do
        (mark "disableIpv6")
        (a ind "inherit disableIpv6;"))
      "desktop-hyprland-seatd"
      (do
        (mark "displayManager" "enableXwayland")
        (a ind "inherit displayManager enableXwayland;"))
      "vm-sys-gui"
      (do
        (mark "displayManager")
        (a ind "inherit displayManager;"))
      "vm-isolated-host"
      (do
        (mark "disableIpv6" "blockVmLanEgress")
        (a ind "inherit disableIpv6 blockVmLanEgress;"))
      "vm-app-guests"
      (do
        (mark "disableIpv6")
        (a ind "inherit disableIpv6;"))
      "etc-overlay-audit"
      (do
        (mark "mutable")
        (a ind "mutable = etcMutable;"))
      "ephemeral-root"
      (do
        (def pdev
          (cond
            (= fs "zfs") (string (or (get-in plan ["zfs" "poolName"]) "rpool") "/root")
            (truthy? (get-in plan ["lvm" "enable"])) (string "/dev/" (or (get-in plan ["lvm" "vgName"]) "vg0") "/root")
            (string "/dev/mapper/" (or (get-in plan ["luksRoot" "mapperName"]) "crypted-root"))))
        (mark "persistDevice")
        (a ind "persistDevice = " (nix-str pdev) ";")
        (when (= fs "zfs")
          (mark "zfsPool")
          (a ind "zfsPool = " (nix-str (or (get-in plan ["zfs" "poolName"]) "rpool")) ";"))))

    # Cross-brick & appliance overrides (sorted deterministically; skip keys already emitted above)
    (each [k v] (sort-by first (pairs ovs))
      (when (not (get written-keys k))
        (mark k)
        (a ind k " = " (format-nix-val v) ";")))

    # Contained App VMs under vm-app-guests
    (when (and (= b "vm-app-guests") (> (length apps) 0))
      (a ind "apps = {")
      (each aname apps
        (def ca (get-in catalog ["isolation" "containedApps" aname]))
        (def sdir (get ca "sharedDirDefault"))
        (def eff-sdir (if (and (string? sdir) (> (length sdir) 0))
                        (string/replace-all "<user>" user-name sdir)
                        nil))
        (def pkgs-list (map format-pkg-ref (get ca "packages")))
        (a ind "  " aname " = {")
        (a ind "    uid                 = " (format-nix-val (get ca "uid")) ";")
        (a ind "    cid                 = " (format-nix-val (get ca "cid")) ";")
        (a ind "    allowUnfree         = " (format-nix-val (get ca "allowUnfree")) ";")
        (a ind "    allowUnfreePackages = " (format-nix-val (get ca "allowUnfreePackages")) ";")
        (a ind "    offline             = " (format-nix-val (get ca "offline")) ";")
        (a ind "    ephemeral           = " (format-nix-val (get ca "ephemeral")) ";")
        (a ind "    clipboardMode       = " (format-nix-val (get ca "clipboardMode")) ";")
        (a ind "    audio               = " (format-nix-val (get ca "audio")) ";")
        (a ind "    fido2               = " (format-nix-val (get ca "fido2")) ";")
        (a ind "    urlBroker           = " (format-nix-val (get ca "urlBroker")) ";")
        (a ind "    memoryMiB           = " (format-nix-val (get ca "memoryMiB")) ";")
        (a ind "    vcpus               = " (format-nix-val (get ca "vcpus")) ";")
        (a ind "    diskSizeGiB         = " (format-nix-val (get ca "diskSizeGiB")) ";")
        (when eff-sdir
          (a ind "    sharedDir           = " (nix-str eff-sdir) ";")
          (a ind "    sharedDirReadOnly   = " (format-nix-val (get ca "sharedDirReadOnly")) ";"))
        (when-let [bc (get ca "borderColor")]
          (when (string? bc)
            (a ind "    borderColor         = " (nix-str bc) ";")))
        (a ind "    command             = " (nix-str (get ca "command")) ";")
        (a ind "    desktopName         = " (nix-str (get ca "desktopName")) ";")
        (a ind "    packages            = p: [ " (string/join pkgs-list " ") " ];")
        (a ind "  };"))
      (a ind "};"))

    (when (> (length lines) 0)
      (array/push blocks [camel lines])))

  (def toggle-lines @[])
  (defn wt [& xs] (array/push toggle-lines (string ;xs)))
  (when has-ipv6
    (wt "  disableIpv6      = " (format-nix-val (get t "disableIpv6")) "; # Flip to false to enable IPv6 across kernel, firewall, Wi-Fi, SSH, and VMs"))
  (when has-net
    (wt "  blockDirectDns   = " (format-nix-val (get t "blockDirectDns")) "; # Flip to false to allow direct port 53/853 bypassing dnscrypt-proxy"))
  (when (or has-net has-wifi)
    (wt "  randomizeMac     = " (format-nix-val (get t "randomizeMac")) "; # Flip to false for static Ethernet/Wi-Fi MAC addresses"))
  (when has-ssh
    (wt "  sshAutoStart     = " (format-nix-val (get t "sshAutoStart")) "; # Flip to true to start sshd at boot (add pubkey to users.users." user-name ".openssh.authorizedKeys.keys)")
    (when has-net
      (wt "  sshOpenPort22    = " (format-nix-val (get t "sshOpenPort22")) "; # Flip to true alongside sshAutoStart to open TCP port 22 in nftables")))
  (when (or has-desk has-sysg)
    (wt "  displayManager   = " (nix-str (get t "displayManager")) "; # \"none\" (TTY) | \"tuigreet\" | \"ly\" | \"agreety\""))
  (when has-desk
    (wt "  enableXwayland   = " (format-nix-val (get t "enableXwayland")) "; # Flip to true only if a legacy X11 app needs XWayland on Host"))
  (when has-vm
    (wt "  blockVmLanEgress = " (format-nix-val (get t "blockVmLanEgress")) "; # Flip to false to allow VM access to RFC1918 LAN"))
  (when has-etcov
    (wt "  etcMutable       = " (format-nix-val (get t "etcMutable")) "; # Flip to true for mutable /.rw-etc/upper with Chimera-style kikko-etc-diff A/M/D tracking"))

  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# kikko-options.nix — Day-2 feature toggles & brick wiring (plain NixOS options)")
  (w "# Edit any toggle below and run: sudo nixos-rebuild switch --flake path:/etc/nixos#" (get spec "hostName"))
  (w "# Vendored `./bricks/` files stay byte-for-byte untouched for trivial upstream `diff -u`.")
  (if (= (length blocks) 0)
    (do
      (w "{ ... }:")
      (w "{")
      (w "  # No brick option overrides active (bare configuration).")
      (w "}"))
    (if two-phase?
      (do
        (w "{ lib, options, ... }:")
        (w "let")
        (when (> (length toggle-lines) 0)
          (w "  # --- Day-2 Feature Toggles (plain Nix literals; zero Kikko runtime) ---")
          (each tl toggle-lines (w tl))
          (w ""))
        (w "  hasBrick = name: (options ? kikko) && (options.kikko ? bricks) && (options.kikko.bricks ? ${name});")
        (w "in")
        (w "{")
        (w "  config = lib.mkMerge [")
        (each [camel lines] blocks
          (w "    (lib.optionalAttrs (hasBrick " (nix-str camel) ") {")
          (w "      kikko.bricks." camel " = {")
          (each ln lines (w ln))
          (w "      };")
          (w "    })"))
        (w "  ];")
        (w "}"))
      (do
        (w (if needs-lib? "{ lib, ... }:" "{ ... }:"))
        (when (> (length toggle-lines) 0)
          (w "let")
          (w "  # --- Day-2 Feature Toggles (plain Nix literals; zero Kikko runtime) ---")
          (each tl toggle-lines (w tl))
          (w "in"))
        (w "{")
        (w "  config.kikko.bricks = {")
        (each [camel lines] blocks
          (w "    " camel " = {")
          (each ln lines (w ln))
          (w "    };"))
        (w "  };")
        (w "}"))))
  (string buf))

(defn- render-flake-nix
  [spec catalog needs-kikko-input? phase1-bricks]
  (def host-name (get spec "hostName"))
  (def system    (get spec "system"))
  (def bricks    (get spec "bricks"))
  (def two-phase (= (get spec "bootstrapMode") "two-phase"))
  (def kikko-url (or (get spec "kikkoUrl") "github:vraelg/kikko"))
  (def pins      (or (get-in catalog ["bootstrapContract" "pinnedInputs"]) {}))
  (def np-rev    (get-in pins ["nixpkgs" "rev"]))
  (def dk-rev    (get-in pins ["disko" "rev"]))
  (def np-url    (if (string? np-rev) (string "github:NixOS/nixpkgs/" np-rev) "github:NixOS/nixpkgs/nixos-26.05"))
  (def dk-url    (if (string? dk-rev) (string "github:nix-community/disko/" dk-rev) "github:nix-community/disko"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# flake.nix — Generated by kikko-plan (Option B: self-owned NixOS flake)")
  (w "{")
  (w "  description = " (nix-str (string "Kikko planned NixOS host (" host-name ")")) ";")
  (w "")
  (w "  inputs = {")
  (w "    nixpkgs.url     = " (nix-str np-url) ";")
  (w "    disko.url       = " (nix-str dk-url) ";")
  (w "    disko.inputs.nixpkgs.follows = \"nixpkgs\";")
  (when needs-kikko-input?
    (w "    kikko.url       = " (nix-str kikko-url) ";")
    (w "    kikko.inputs.nixpkgs.follows = \"nixpkgs\";")
    (w "    kikko.inputs.disko.follows   = \"disko\";"))
  (w "  };")
  (w "")
  (w "  outputs = { nixpkgs, disko" (if needs-kikko-input? ", kikko" "") ", ... }:")
  (w "    let")
  (w "      # --- config.h ---")
  (w "      hostName = " (nix-str host-name) ";")
  (w "      system   = " (nix-str system) ";")
  (w "      bricks   = [ " (string/join (map nix-str bricks) " ") " ];")
  (w "      # --- /config.h ---")
  (w "")
  (w "      resolveBrick = b:")
  (if needs-kikko-input?
    (w "        if builtins.pathExists (./bricks + \"/${b}.nix\") then (./bricks + \"/${b}.nix\") else kikko.nixosModules.${b};")
    (w "        ./bricks + \"/${b}.nix\";"))
  (w "      mkHost = selectedBricks: nixpkgs.lib.nixosSystem {")
  (w "        inherit system;")
  (w "        modules = [")
  (w "          disko.nixosModules.disko")
  (w "          ./disko.nix")
  (w "          ./configuration.nix")
  (w "          ./kikko-options.nix")
  (w "        ] ++ map resolveBrick selectedBricks;")
  (w "      };")
  (w "    in")
  (w "    {")
  (w "      packages.${system}.disko = disko.packages.${system}.disko;")
  (w "      nixosConfigurations.${hostName} = mkHost bricks;")
  (when two-phase
    (w "      # Lean Phase-1 base (omits heavy custom kernel / VM bricks until run-hydrate.sh on NVMe):")
    (w "      nixosConfigurations.\"${hostName}-phase1\" = mkHost [ " (string/join (map nix-str phase1-bricks) " ") " ];"))
  (w "    };")
  (w "}")
  (string buf))

(defn- render-run-install-sh
  [spec layout needs-pw-file? pw-install-path]
  (def host-name     (get spec "hostName"))
  (def user-name     (get spec "user"))
  (def two-phase     (= (get spec "bootstrapMode") "two-phase"))
  (def target-attr   (if two-phase (string host-name "-phase1") host-name))
  (def plan          (get layout "storagePlan"))
  (def rec           (get layout "recovery"))
  (def target-disk   (get plan "targetDisk"))
  (def sep-boot?     (truthy? (get plan "usesSeparateBootDisk")))
  (def boot-disk     (if sep-boot? (get plan "bootDisk") ""))
  (def has-ephemeral (truthy? (some |(= $ "ephemeral-root") (get spec "bricks"))))
  (def has-etc-ov    (truthy? (some |(= $ "etc-overlay-audit") (get spec "bricks"))))
  (def has-ssh       (truthy? (some |(= $ "ssh-sftp-airlock") (get spec "bricks"))))
  (def limine-sb     (and (= (get-in plan ["boot" "loader"]) "limine")
                          (truthy? (get-in plan ["boot" "limine" "secureBoot"]))))
  # Backing location on target filesystem mounted at /mnt during LiveUSB install:
  # - ephemeral-root: Disko mounts the persistent root backing volume at /mnt, which mounts at /persist on Boot #1 -> /mnt/static/nixos becomes /persist/static/nixos (bind-mounted to /etc/nixos).
  # - etc-overlay-audit (without ephemeral-root): /var/lib/kikko-nixos is bind-mounted onto /etc/nixos on Boot #1 -> install into /mnt/var/lib/kikko-nixos.
  # - standard root: install directly into /mnt/etc/nixos.
  (def nixos-dst
    (cond
      has-ephemeral "/mnt/static/nixos"
      has-etc-ov    "/mnt/var/lib/kikko-nixos"
      "/mnt/etc/nixos"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "#!/usr/bin/env bash")
  (w "# run-install.sh — Stage-3 Dumb Executor generated by kikko-plan (READ BEFORE RUNNING)")
  (w "# Executes ONLY the explicit partitioning, NixOS install, and teardown steps below, then disappears.")
  (w "# Requires ZERO git on LiveUSB and treats $PLAN_DIR strictly read-only.")
  (w "set -euo pipefail")
  (w "")
  (w "AUTO_YES=0")
  (w "if [ \"${1:-}\" = \"--yes\" ]; then AUTO_YES=1; fi")
  (w "PLAN_DIR=\"$(cd \"$(dirname \"$0\")\" && pwd)\"")
  (w "HOST=" (sh-sq host-name))
  (w "TARGET_ATTR=" (sh-sq target-attr))
  (w "USER_NAME=" (sh-sq user-name))
  (w "TARGET_DISK=" (sh-sq target-disk))
  (when sep-boot?
    (w "BOOT_DISK=" (sh-sq boot-disk)))
  (w "INSTALL_MOUNTED=0")
  (w "PW_TMP=\"\"")
  (w "WORK_DIR=\"\"")
  (w "BOOT_TMP=\"\"")
  (w "HW_TMP=\"\"")
  (w "")
  (w "teardown_storage() {")
  (each step (get rec "teardownSteps")
    (w "  " (string/replace-all "sudo " "" step) " || true"))
  (w "}")
  (w "")
  (w "on_exit() {")
  (w "  local rc=$?")
  (w "  [ -n \"${PW_TMP:-}\" ] && rm -f \"$PW_TMP\"")
  (w "  [ -n \"${BOOT_TMP:-}\" ] && rm -f \"$BOOT_TMP\"")
  (w "  [ -n \"${HW_TMP:-}\" ] && rm -f \"$HW_TMP\"")
  (w "  [ -n \"${WORK_DIR:-}\" ] && rm -rf \"$WORK_DIR\"")
  (w "  if [ \"$INSTALL_MOUNTED\" -eq 1 ]; then")
  (w "    echo \"==> Cleaning up mounted target storage...\" >&2")
  (w "    teardown_storage")
  (w "  fi")
  (w "  exit \"$rc\"")
  (w "}")
  (w "trap on_exit EXIT")
  (w "")
  (w "if [ \"$(id -u)\" -ne 0 ]; then")
  (w "  echo \"ERROR: run-install.sh must be executed as root (sudo $0)\" >&2")
  (w "  exit 1")
  (w "fi")
  (w "if [ ! -d /sys/firmware/efi/efivars ]; then")
  (w "  echo \"ERROR: UEFI variables missing (/sys/firmware/efi/efivars); boot LiveUSB in UEFI mode.\" >&2")
  (w "  exit 1")
  (w "fi")
  (w "")
  (w "echo \"=== KIKKO STAGE-3 INSTALLER (Host: $HOST, Attr: $TARGET_ATTR) ===\"")
  (if sep-boot?
    (do
      (w "echo \"WARNING: Disko will DESTROY ALL DATA on BOTH $TARGET_DISK AND $BOOT_DISK!\"")
      (w "lsblk -o NAME,SIZE,MODEL,TRAN \"$TARGET_DISK\" \"$BOOT_DISK\" || true")
      (w "if [ \"$AUTO_YES\" -ne 1 ]; then")
      (w "  printf 'Type YES to wipe %s and %s and install NixOS: ' \"$TARGET_DISK\" \"$BOOT_DISK\"")
      (w "  read -r CONFIRM")
      (w "  [ \"$CONFIRM\" = \"YES\" ] || { echo \"Aborted.\" >&2; exit 1; }")
      (w "fi"))
    (do
      (w "echo \"WARNING: Disko will DESTROY ALL DATA on $TARGET_DISK!\"")
      (w "lsblk -o NAME,SIZE,MODEL,TRAN \"$TARGET_DISK\" || true")
      (w "if [ \"$AUTO_YES\" -ne 1 ]; then")
      (w "  printf 'Type YES to wipe %s and %s: ' \"$TARGET_DISK\" \"install NixOS\"")
      (w "  read -r CONFIRM")
      (w "  [ \"$CONFIRM\" = \"YES\" ] || { echo \"Aborted.\" >&2; exit 1; }")
      (w "fi")))
  (w "")
  (w "# Verify mandatory read-only staging manifest before touching disks (fail-closed)")
  (w "[ -f \"$PLAN_DIR/SHA256SUMS\" ] || { echo \"ERROR: missing mandatory $PLAN_DIR/SHA256SUMS manifest.\" >&2; exit 1; }")
  (w "(cd \"$PLAN_DIR\" && sha256sum -c --strict --quiet SHA256SUMS)")
  (w "")
  (w "# Keep $PLAN_DIR strictly read-only; use an ephemeral root-owned WORK_DIR only if flake.lock must be created")
  (w "DISKO_FLAKE_DIR=\"$PLAN_DIR\"")
  (w "if [ ! -f \"$PLAN_DIR/flake.lock\" ]; then")
  (w "  WORK_DIR=\"$(mktemp -d /tmp/kikko-install-work.XXXXXX)\"")
  (w "  chmod 0700 \"$WORK_DIR\"")
  (w "  for f in flake.nix disko.nix configuration.nix kikko-options.nix; do")
  (w "    [ -f \"$PLAN_DIR/$f\" ] && install -o root -g root -m 0644 \"$PLAN_DIR/$f\" \"$WORK_DIR/$f\"")
  (w "  done")
  (w "  if [ -d \"$PLAN_DIR/bricks\" ]; then")
  (w "    mkdir -p \"$WORK_DIR/bricks\"")
  (w "    for bf in \"$PLAN_DIR\"/bricks/*.nix; do")
  (w "      [ -f \"$bf\" ] && install -o root -g root -m 0644 \"$bf\" \"$WORK_DIR/bricks/$(basename \"$bf\")\"")
  (w "    done")
  (w "  fi")
  (w "  nix --experimental-features \"nix-command flakes\" flake lock \"path:$WORK_DIR\"")
  (w "  DISKO_FLAKE_DIR=\"$WORK_DIR\"")
  (w "fi")
  (w "")
  (w "# 1. Partition, encrypt, format, and mount target storage using locked .#disko")
  (w "nix --experimental-features \"nix-command flakes\" run \"path:$DISKO_FLAKE_DIR#disko\" -- --mode destroy,format,mount \"$DISKO_FLAKE_DIR/disko.nix\"")
  (w "INSTALL_MOUNTED=1")
  (w "")
  (w "# 2. Stage root-owned NixOS configuration into target & generate hardware-configuration.nix")
  (w "DEST_NIXOS=" (sh-sq nixos-dst))
  (w "mkdir -p \"$DEST_NIXOS\"")
  (w "chown root:root \"$DEST_NIXOS\"")
  (w "chmod 0755 \"$DEST_NIXOS\"")
  (w "for f in flake.nix flake.lock disko.nix configuration.nix kikko-options.nix RECOVERY.md PLAN-SUMMARY.txt; do")
  (w "  [ -f \"$PLAN_DIR/$f\" ] && install -o root -g root -m 0644 \"$PLAN_DIR/$f\" \"$DEST_NIXOS/$f\"")
  (w "done")
  (w "if [ -n \"$WORK_DIR\" ] && [ -f \"$WORK_DIR/flake.lock\" ]; then")
  (w "  install -o root -g root -m 0644 \"$WORK_DIR/flake.lock\" \"$DEST_NIXOS/flake.lock\"")
  (w "fi")
  (w "if [ -d \"$PLAN_DIR/bricks\" ]; then")
  (w "  mkdir -p \"$DEST_NIXOS/bricks\"")
  (w "  chown root:root \"$DEST_NIXOS/bricks\"")
  (w "  chmod 0755 \"$DEST_NIXOS/bricks\"")
  (w "  for bf in \"$PLAN_DIR\"/bricks/*.nix; do")
  (w "    [ -f \"$bf\" ] && install -o root -g root -m 0644 \"$bf\" \"$DEST_NIXOS/bricks/$(basename \"$bf\")\"")
  (w "  done")
  (w "fi")
  (when two-phase
    (w "[ -f \"$PLAN_DIR/run-hydrate.sh\" ] && install -o root -g root -m 0600 \"$PLAN_DIR/run-hydrate.sh\" \"$DEST_NIXOS/run-hydrate.sh\""))
  (w "HW_TMP=\"$(mktemp \"$DEST_NIXOS/.hw.XXXXXX\")\"")
  (w "nixos-generate-config --no-filesystems --root /mnt --show-hardware-config > \"$HW_TMP\"")
  (w "[ -s \"$HW_TMP\" ] || { echo \"ERROR: nixos-generate-config produced empty hardware-configuration.nix\" >&2; exit 1; }")
  (w "install -o root -g root -m 0644 \"$HW_TMP\" \"$DEST_NIXOS/hardware-configuration.nix\"")
  (w "rm -f \"$HW_TMP\"")
  (w "HW_TMP=\"\"")
  (w "sed -i 's/includeHardwareConfig = false;/includeHardwareConfig = true;/' \"$DEST_NIXOS/configuration.nix\"")
  (w "")
  (if needs-pw-file?
    (do
      (w "# 3. Provision declarative password hash & persistent identity layout (users.mutableUsers = false)")
      (w "PW_DEST=" (sh-sq pw-install-path))
      (w "PW_DIR=\"$(dirname \"$PW_DEST\")\"")
      (w "mkdir -p \"$PW_DIR\"")
      (w "chown root:root \"$PW_DIR\"")
      (w "chmod 0700 \"$PW_DIR\"")
      (when has-ephemeral
        (w "mkdir -p /mnt/static /mnt/static/ssh")
        (w "chown root:root /mnt/static /mnt/static/ssh")
        (w "chmod 0755 /mnt/static")
        (w "chmod 0700 /mnt/static/ssh")
        (w "if [ ! -s /mnt/static/machine-id ]; then")
        (w "  { head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n'; printf '\\n'; } > /mnt/static/machine-id")
        (w "  chown root:root /mnt/static/machine-id && chmod 0444 /mnt/static/machine-id")
        (w "fi")
        (when has-ssh
          (w "if [ ! -s /mnt/static/ssh/ssh_host_ed25519_key ] && command -v ssh-keygen >/dev/null 2>&1; then")
          (w "  ssh-keygen -q -t ed25519 -N '' -f /mnt/static/ssh/ssh_host_ed25519_key")
          (w "  chown root:root /mnt/static/ssh/ssh_host_ed25519_key /mnt/static/ssh/ssh_host_ed25519_key.pub")
          (w "  chmod 0600 /mnt/static/ssh/ssh_host_ed25519_key && chmod 0644 /mnt/static/ssh/ssh_host_ed25519_key.pub")
          (w "fi")))
      (when (and has-etc-ov (not has-ephemeral) has-ssh)
        (w "mkdir -p /mnt/var/lib/kikko-ssh")
        (w "chown root:root /mnt/var/lib/kikko-ssh && chmod 0700 /mnt/var/lib/kikko-ssh"))
      (w "if [ ! -s \"$PW_DEST\" ]; then")
      (w "  if command -v mkpasswd >/dev/null 2>&1; then")
      (w "    HASH_CMD=\"mkpasswd\"")
      (w "  elif command -v openssl >/dev/null 2>&1; then")
      (w "    HASH_CMD=\"openssl\"")
      (w "  else")
      (w "    echo \"ERROR: neither mkpasswd nor openssl found on LiveUSB to hash password.\" >&2")
      (w "    exit 1")
      (w "  fi")
      (w "  while true; do")
      (w "    read -r -s -p \"Enter login password for user '$USER_NAME': \" PW1")
      (w "    echo \"\"")
      (w "    read -r -s -p \"Confirm login password for user '$USER_NAME': \" PW2")
      (w "    echo \"\"")
      (w "    if [ -z \"$PW1\" ]; then")
      (w "      echo \"Password cannot be empty; try again.\" >&2")
      (w "    elif [ \"$PW1\" != \"$PW2\" ]; then")
      (w "      echo \"Passwords do not match; try again.\" >&2")
      (w "    else")
      (w "      break")
      (w "    fi")
      (w "  done")
      (w "  PW_TMP=\"$(mktemp \"$PW_DIR/.pw.XXXXXX\")\"")
      (w "  chown root:root \"$PW_TMP\"")
      (w "  chmod 0400 \"$PW_TMP\"")
      (w "  if [ \"$HASH_CMD\" = \"mkpasswd\" ]; then")
      (w "    printf '%s\\n' \"$PW1\" | mkpasswd -m yescrypt -s > \"$PW_TMP\"")
      (w "  else")
      (w "    printf '%s\\n' \"$PW1\" | openssl passwd -6 -stdin > \"$PW_TMP\"")
      (w "  fi")
      (w "  unset PW1 PW2")
      (w "  [ -s \"$PW_TMP\" ] || { echo \"ERROR: empty password hash\" >&2; exit 1; }")
      (w "  mv -f \"$PW_TMP\" \"$PW_DEST\"")
      (w "  PW_TMP=\"\"")
      (w "fi"))
    (do
      (w "# 3. Mutable users enabled; user password will be set via nixos-enter after nixos-install.")))
  (w "")
  (w "# 4. Install NixOS closure cleanly")
  (w "nixos-install --no-root-passwd --flake \"path:$DEST_NIXOS#$TARGET_ATTR\"")
  (when (not needs-pw-file?)
    (w "echo \"Set password for user '$USER_NAME':\"")
    (w "nixos-enter --root /mnt -- /nix/var/nix/profiles/system/sw/bin/passwd -- \"$USER_NAME\""))
  (w "")
  (w "# 5. Seal stock-CLI integrity manifests (BOOT.sha256 & PERSIST-STATIC.mtree hashed INSIDE SHA256SUMS)")
  (w "if [ -d /mnt/boot ]; then")
  (w "  BOOT_TMP=\"$(mktemp \"$DEST_NIXOS/.boot.XXXXXX\")\"")
  (w "  (cd /mnt/boot && while IFS= read -r -d '' f; do sha256sum \"${f#./}\"; done < <(LC_ALL=C find . -type f -print0 | LC_ALL=C sort -z)) > \"$BOOT_TMP\"")
  (w "  [ -s \"$BOOT_TMP\" ] || { echo \"ERROR: /mnt/boot contains zero files after nixos-install\" >&2; exit 1; }")
  (w "  mv -f \"$BOOT_TMP\" \"$DEST_NIXOS/BOOT.sha256\"")
  (w "  BOOT_TMP=\"\"")
  (w "  chown root:root \"$DEST_NIXOS/BOOT.sha256\" && chmod 0644 \"$DEST_NIXOS/BOOT.sha256\"")
  (w "fi")
  (when has-ephemeral
    (w "if command -v bsdtar >/dev/null 2>&1 && [ -d /mnt/static ]; then")
    (w "  (cd /mnt/static && LC_ALL=C bsdtar --format mtree --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C sort) > \"$DEST_NIXOS/PERSIST-STATIC.mtree\"")
    (w "  chown root:root \"$DEST_NIXOS/PERSIST-STATIC.mtree\" && chmod 0644 \"$DEST_NIXOS/PERSIST-STATIC.mtree\"")
    (w "else")
    (w "  echo \"WARNING: bsdtar not present on LiveUSB; PERSIST-STATIC.mtree was NOT created. After Boot #1, seal it with bsdtar and refresh /etc/nixos/SHA256SUMS (see RECOVERY.md).\" >&2")
    (w "fi"))
  (w "(cd \"$DEST_NIXOS\" && while IFS= read -r -d '' f; do sha256sum \"${f#./}\"; done < <(LC_ALL=C find . -maxdepth 2 -type f ! -name 'SHA256SUMS*' ! -name 'run-hydrate.sh' -print0 | LC_ALL=C sort -z)) > \"$DEST_NIXOS/SHA256SUMS\"")
  (w "chown root:root \"$DEST_NIXOS/SHA256SUMS\" && chmod 0644 \"$DEST_NIXOS/SHA256SUMS\"")
  (when limine-sb
    (w "echo \"NOTE: Limine Secure Boot was enabled — boot into UEFI Setup Mode, run 'sudo sbctl create-keys && sudo sbctl enroll-keys && sudo nixos-rebuild boot', then refresh /etc/nixos/BOOT.sha256 + SHA256SUMS (see RECOVERY.md) and enable Secure Boot in UEFI.\""))
  (w "")
  (w "# 6. Clean unmount & storage teardown")
  (w "teardown_storage")
  (w "INSTALL_MOUNTED=0")
  (w "echo \"Install complete. Remove LiveUSB and reboot.\"")
  (when two-phase
    (w "echo \"After booting NVMe, run 'sudo bash /etc/nixos/run-hydrate.sh' once to complete Phase-2 hydration.\""))
  (string buf))

(defn- render-run-hydrate-sh
  [spec]
  (def host-name (get spec "hostName"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "#!/usr/bin/env bash")
  (w "# run-hydrate.sh — Stage-3 Phase-2 NVMe Hydration Executor generated by kikko-plan")
  (w "# Builds full custom kernel / VM Guest images on NVMe with rescue GC root, switches, and removes itself.")
  (w "# Run via: sudo bash /etc/nixos/run-hydrate.sh (compatible with noexec /etc/nixos under ephemeral-root).")
  (w "set -euo pipefail")
  (w "")
  (w "HOST=" (sh-sq host-name))
  (w "if [ \"$(id -u)\" -ne 0 ]; then")
  (w "  echo \"ERROR: run-hydrate.sh must be executed as root (sudo bash $0)\" >&2")
  (w "  exit 1")
  (w "fi")
  (w "if [ ! -f /etc/nixos/flake.nix ]; then")
  (w "  echo \"ERROR: /etc/nixos/flake.nix not found.\" >&2")
  (w "  exit 1")
  (w "fi")
  (w "if [ -f /etc/nixos/SHA256SUMS ]; then")
  (w "  echo \"==> Verifying /etc/nixos/SHA256SUMS before Phase-2 hydration\"")
  (w "  (cd /etc/nixos && sha256sum -c --strict --quiet SHA256SUMS)")
  (w "fi")
  (w "")
  (w "# Pin current Phase-1 bootable generation as an explicit rescue GC root before building full config.")
  (w "mkdir -p /nix/var/nix/gcroots")
  (w "if [ -L /run/current-system ]; then")
  (w "  ln -sfn \"$(readlink -f /run/current-system)\" /nix/var/nix/gcroots/kikko-phase1-rescue")
  (w "fi")
  (w "")
  (w "echo \"==> Building and activating full configuration path:/etc/nixos#$HOST\"")
  (w "nixos-rebuild boot --flake \"path:/etc/nixos#$HOST\"")
  (w "echo \"==> Phase-2 hydration built cleanly and installed as next boot default.\"")
  (w "echo \"==> Removing one-shot /etc/nixos/run-hydrate.sh so zero installer scripts remain.\"")
  (w "rm -f /etc/nixos/run-hydrate.sh")
  (w "if [ -f /etc/nixos/BOOT.sha256 ] && [ -d /boot ]; then")
  (w "  BOOT_TMP=\"$(mktemp /etc/nixos/.boot.XXXXXX)\"")
  (w "  (cd /boot && while IFS= read -r -d '' f; do sha256sum \"${f#./}\"; done < <(LC_ALL=C find . -type f -print0 | LC_ALL=C sort -z)) > \"$BOOT_TMP\"")
  (w "  [ -s \"$BOOT_TMP\" ] || { rm -f \"$BOOT_TMP\"; echo \"ERROR: /boot empty after nixos-rebuild boot\" >&2; exit 1; }")
  (w "  mv -f \"$BOOT_TMP\" /etc/nixos/BOOT.sha256")
  (w "  chown root:root /etc/nixos/BOOT.sha256 && chmod 0644 /etc/nixos/BOOT.sha256")
  (w "fi")
  (w "if [ -f /etc/nixos/SHA256SUMS ]; then")
  (w "  (cd /etc/nixos && while IFS= read -r -d '' f; do sha256sum \"${f#./}\"; done < <(LC_ALL=C find . -maxdepth 2 -type f ! -path './.git/*' ! -name 'SHA256SUMS*' ! -name 'run-hydrate.sh' -print0 | LC_ALL=C sort -z)) > /etc/nixos/SHA256SUMS")
  (w "  chown root:root /etc/nixos/SHA256SUMS && chmod 0644 /etc/nixos/SHA256SUMS")
  (w "  (cd /etc/nixos && sha256sum -c --strict --quiet SHA256SUMS)")
  (w "fi")
  (w "echo \"Reboot into your hydrated system.\"")
  (string buf))

(defn- render-plan-summary
  [spec layout out-dir emitted-files needs-kikko-input?]
  (def plan (get layout "storagePlan"))
  (def acks (or (get spec "acceptedDowngrades") @[]))
  (def ack-cli
    (if (> (length acks) 0)
      (string " " (string/join (map |(string "--ack-downgrade " $) acks) " "))
      ""))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "=== KIKKO STAGE-1 PLAN SUMMARY (UNPRIVILEGED — ZERO DISK WRITES PERFORMED) ===")
  (w "Staging dir:    " out-dir)
  (when-let [prof (get spec "profile")]
    (w "Profile:        " prof))
  (w "Host / System:  " (get spec "hostName") " (" (get spec "system") "), user=" (get spec "user"))
  (w "Storage:        " (get plan "filesystem")
     (if (get-in plan ["lvm" "enable"]) (if (get-in plan ["lvm" "thinPool"]) "+thin-lvm" "+lvm") "")
     " enc=" (get-in plan ["encryption" "mode"])
     (if (truthy? (get plan "detachedHeader")) "+detached-header" "")
     " boot=" (get-in plan ["boot" "loader"]) "-" (get-in plan ["boot" "layout"])
     " disk=" (get plan "targetDisk")
     (if (truthy? (get plan "usesSeparateBootDisk")) (string " bootDisk=" (get plan "bootDisk")) ""))
  (w "Bootstrap mode: " (get spec "bootstrapMode"))
  (w "Target inputs:  " (if needs-kikko-input? "nixpkgs + disko + kikko (kernel/VM isolation)" "nixpkgs + disko ONLY (zero kikko input on disk)"))
  (w "Bricks:         " (if (> (length (get spec "bricks")) 0) (string/join (get spec "bricks") ", ") "none"))
  (when (> (length (get spec "containedApps")) 0)
    (w "Contained Apps: " (string/join (get spec "containedApps") ", ")))
  (when (> (length acks) 0)
    (w "Policy Acks:    " (string/join acks ", ")))
  (w "")
  (w "Emitted files (exact manifest):")
  (each f emitted-files (w "  - " f))
  (w "  - SHA256SUMS")
  (w "")
  (w "Stage-2 Human Inspection Gate (run BEFORE invoking sudo):")
  (w "  1. Stock coreutils check:       (cd " out-dir " && sha256sum -c --strict SHA256SUMS)")
  (w "  2. Full policy & AST verify:    janet ./scripts/kikko-plan.janet verify " out-dir ack-cli)
  (w "  3. Inspect every file on disk:  find " out-dir " -ls")
  (w "  4. Read dumb shell executor:    less " out-dir "/run-install.sh")
  (w "  5. Review Day-2 feature gates:  less " out-dir "/kikko-options.nix " out-dir "/disko.nix " out-dir "/configuration.nix")
  (w "Stage-3 Execution (runs once and disappears from target disk):")
  (w "  sudo " out-dir "/run-install.sh")
  (string buf))

(def- allowed-staging-root-files
  {"flake.nix" true
   "flake.lock" true
   "disko.nix" true
   "configuration.nix" true
   "hardware-configuration.nix" true
   "kikko-options.nix" true
   "RECOVERY.md" true
   "PLAN-SUMMARY.txt" true
   "SHA256SUMS" true
   "BOOT.sha256" true
   "PERSIST-STATIC.mtree" true
   "run-install.sh" true
   "run-hydrate.sh" true})

(defn- extract-quoted-list
  "Extract all double-quoted strings between the first `[` and matching `]` in `tr`."
  [tr label]
  (def b1 (string/find "[" tr))
  (def b2 (when b1 (string/find "]" tr b1)))
  (when (or (nil? b1) (nil? b2))
    (error (string "flake.nix: malformed bracket list in " label)))
  (def inner (string/slice tr (+ b1 1) b2))
  (def items @[])
  (var pos 0)
  (while true
    (def q1 (string/find "\"" inner pos))
    (when (nil? q1) (break))
    (def q2 (string/find "\"" inner (+ q1 1)))
    (when (nil? q2) (error (string "flake.nix: unterminated string in " label)))
    (array/push items (string/slice inner (+ q1 1) q2))
    (set pos (+ q2 1)))
  items)

(defn- extract-flake-bricks
  "Extract `bricks = [ \"...\" ];` and optional `-phase1` `mkHost [ \"...\" ];` lists from `flake.nix`."
  [flake-raw]
  (var main-bricks nil)
  (var p1-bricks nil)
  (each ln (string/split "\n" flake-raw)
    (def tr (string/trim ln))
    (when (and (nil? main-bricks) (string/has-prefix? "bricks" tr) (string/find "=" tr) (string/find "[" tr) (string/find "]" tr))
      (set main-bricks (extract-quoted-list tr "bricks")))
    (when (and (string/find "-phase1\"" tr) (string/find "mkHost [" tr))
      (set p1-bricks (extract-quoted-list tr "phase1-bricks"))))
  (when (nil? main-bricks)
    (error "flake.nix: missing canonical 'bricks = [ ... ];' declaration"))
  {:bricks main-bricks :phase1Bricks p1-bricks})

(def- hex40-peg (peg/compile '(* (repeat 40 (+ (range "09") (range "af"))) -1)))

(defn- resolve-pinned-kikko-url
  "When using default unpinned `github:vraelg/kikko` inside a local Git checkout, auto-pin to `?rev=<HEAD>` so even Stage-2/3 locking never pulls a floating branch."
  [repo-root raw-url]
  (if (and (= raw-url "github:vraelg/kikko") repo-root)
    (if-let [git-bin (common/which "git")]
      (let [r (common/run-proc [git-bin "-C" repo-root "rev-parse" "HEAD"])
            sha (string/ascii-lower (string/trim (or (get r :stdout) "")))]
        (if (and (= (get r :exit-code) 0) (peg/match hex40-peg sha))
          (string "github:vraelg/kikko?rev=" sha)
          raw-url))
      raw-url)
    raw-url))

(defn- check-options-policy-text
  "Evaluate `opts-text` via strict positive grammar + sandboxed pure Nix and enforce `catalog.bootstrapContract.securityPolicy` against `ack-map`."
  [cat bricks opts-text ack-map]
  (def camels @[])
  (each b bricks
    (def root (get-in cat ["bricks" b "optionRoot"]))
    (when root (array/push camels (last (string/split "." root)))))
  (def tmp-p (string "/tmp/kikko-plan-pol-" (common/unique-tmp-tag) ".nix"))
  (spit tmp-p opts-text)
  (defer (try (os/rm tmp-p) ([_] nil))
    (def resolved (policy/evaluate-kikko-options-nix tmp-p camels))
    (policy/enforce-options-security-policy cat bricks resolved ack-map)))

(defn- cmd-verify-staging
  "Audit a Stage-1 staging (or installed) directory: zero hidden dotfiles, zero symlinks, regular files only, strict file allowlist, SHA256SUMS integrity, flake.nix wiring & bricks cross-check, fail-closed flake.lock graph+pin check, vendored brick catalog digests, strict positive grammar + sandboxed kikko-options.nix & hardware-configuration.nix + 16-brick/per-VM securityPolicy, nix-parse, bash -n, and shellcheck."
  [dir &opt repo-root ack-list skip-catalog?]
  (when (not (common/dir-exists? dir))
    (error (string "staging directory does not exist: " dir)))
  (reject-symlink-ancestors dir)
  (def sc-bin (common/which "shellcheck"))
  (def req-files @["flake.nix" "disko.nix" "configuration.nix" "kikko-options.nix" "RECOVERY.md" "SHA256SUMS"])
  (each rf req-files
    (def p (common/path-join dir rf))
    (def st (os/lstat p))
    (when (or (nil? st) (not= (get st :mode) :file))
      (error (string "staging directory missing required regular file: " rf))))
  (var count 0)
  (def non-manifest-rels @[])
  (def vendored-bricks @[])
  (defn walk-check [cur rel-prefix]
    (each entry (sort (os/dir cur))
      (when (string/has-prefix? "." entry)
        (error (string "staging directory contains unexpected hidden dotfile: " (if (= rel-prefix "") entry (string rel-prefix "/" entry)))))
      (def abs (common/path-join cur entry))
      (def rel (if (= rel-prefix "") entry (string rel-prefix "/" entry)))
      (def st (os/lstat abs))
      (when (nil? st) (error (string "failed to lstat staging entry: " rel)))
      (def mode (get st :mode))
      (when (= mode :link)
        (error (string "staging directory contains disallowed symlink: " rel)))
      (cond
        (= mode :directory)
        (do
          (when (not= rel "bricks")
            (error (string "staging directory contains unexpected subdirectory: " rel)))
          (walk-check abs rel))

        (= mode :file)
        (do
          (if (= rel-prefix "")
            (when (not (get allowed-staging-root-files entry))
              (error (string "staging directory contains unexpected untracked file: " rel)))
            (do
              (when (or (not= rel-prefix "bricks") (not (string/has-suffix? ".nix" entry)))
                (error (string "staging directory contains unexpected file under bricks/: " rel)))
              (array/push vendored-bricks (string/slice entry 0 (- (length entry) 4)))))
          (++ count)
          (when (not= rel "SHA256SUMS")
            (array/push non-manifest-rels rel))
          (when (string/has-suffix? ".nix" rel)
            (def pr (common/run-proc (array/concat @["nix-instantiate"] (common/nix-store-args) @["--parse" abs])))
            (when (not= (get pr :exit-code) 0)
              (error (string "nix-instantiate --parse failed on " rel ": " (get pr :stderr)))))
          (when (string/has-suffix? ".sh" rel)
            (def br (common/run-proc ["bash" "-n" abs]))
            (when (not= (get br :exit-code) 0)
              (error (string "bash -n failed on " rel ": " (get br :stderr))))
            (when sc-bin
              (def sr (common/run-proc [sc-bin "-s" "bash" "-S" "warning" abs]))
              (when (not= (get sr :exit-code) 0)
                (error (string "shellcheck failed on " rel ":\n" (get sr :stdout) (get sr :stderr)))))))

        (error (string "staging directory contains disallowed non-regular file (" mode "): " rel)))))
  (walk-check dir "")

  # 1. Stock-CLI SHA256SUMS exact coverage & digest verification (every regular non-SHA256SUMS file MUST be covered)
  (policy/verify-sha256-manifest dir "SHA256SUMS" non-manifest-rels)

  # 2. Strict positive grammar + sandboxed AST validation of hardware-configuration.nix when present
  (def hw-p (common/path-join dir "hardware-configuration.nix"))
  (when (common/file-exists? hw-p)
    (policy/validate-hardware-configuration-nix (slurp hw-p)))

  # 3. Catalog brick digest, flake.nix wiring/bricks consistency, fail-closed flake.lock pin check & securityPolicy enforcement
  (def has-cat (and repo-root (common/file-exists? (common/path-join repo-root "bricks/appliances.nix"))))
  (when (and (not has-cat) (not skip-catalog?))
    (error "cannot locate Kikko catalog (bricks/appliances.nix) to verify brick digests, flake.lock pins, and securityPolicy; run from the Kikko repo or pass --skip-catalog explicitly"))
  (var accepted-acks @[])
  (var flake-lock-checked false)
  (when has-cat
    (def cat (load-catalog repo-root))
    (def flake-raw (string (slurp (common/path-join dir "flake.nix"))))
    # Verify flake.nix retains canonical module imports (prevents silent dropping of kikko-options.nix)
    (each req-mod ["./disko.nix" "./configuration.nix" "./kikko-options.nix"]
      (when (not (string/find req-mod flake-raw))
        (error (string "flake.nix missing required module import: " req-mod))))
    (def extracted (extract-flake-bricks flake-raw))
    (def flake-bricks (get extracted :bricks))
    (def p1-bricks (get extracted :phase1Bricks))
    (def needs-kikko? (truthy? (string/find "kikko.url" flake-raw)))
    (def flake-brick-set @{})
    (def flake-imported-files @{})
    (def flake-camels @[])
    (each b flake-bricks
      (def bmeta (or (get-in cat ["bricks" b])
                     (error (string "unknown brick declared in flake.nix: " b))))
      (put flake-brick-set b true)
      (when-let [r (get bmeta "optionRoot")]
        (array/push flake-camels (last (string/split "." r))))
      (when (not (truthy? (get bmeta "standaloneCopy")))
        (each tf (keys (or (get bmeta "transitiveFiles") {}))
          (put flake-imported-files tf true))))
    (def vendored-set @{})
    (each b vendored-bricks
      (put vendored-set b true)
      (when (not (get flake-brick-set b))
        (error (string "vendored brick bricks/" b ".nix is not declared in flake.nix bricks list")))
      (def bmeta (get-in cat ["bricks" b]))
      (def got-sha (policy/sha256-str (slurp (common/path-join dir (string "bricks/" b ".nix")))))
      (def want-sha (get bmeta "sha256"))
      (when (not= got-sha want-sha)
        (error (string "vendored brick tampered: bricks/" b ".nix SHA-256 mismatch (expected " want-sha ", got " got-sha ")"))))
    (each b flake-bricks
      (def bmeta (get-in cat ["bricks" b]))
      (when (and (truthy? (get bmeta "standaloneCopy"))
                 (not (get flake-imported-files (get bmeta "file")))
                 (not (get vendored-set b)))
        (error (string "standalone brick '" b "' declared in flake.nix is missing from bricks/" b ".nix"))))
    # Fail-closed flake.lock verification: mandatory for zero-kikko plans; when absent on flake-linked plans verify exact pinned revs in flake.nix!
    (def lock-p (common/path-join dir "flake.lock"))
    (if (common/file-exists? lock-p)
      (do
        (policy/validate-flake-lock-pins lock-p cat needs-kikko?)
        (set flake-lock-checked true))
      (if (not needs-kikko?)
        (error "flake.lock missing for zero-kikko plan (fail-closed: seed or lock flake.lock before install)")
        (do
          (def pins (or (get-in cat ["bootstrapContract" "pinnedInputs"]) {}))
          (each inp ["nixpkgs" "disko"]
            (when-let [rev (get-in pins [inp "rev"])]
              (when (not (string/find rev flake-raw))
                (error (string "flake.lock is absent and flake.nix does not pin '" inp "' to expected rev " rev)))))
          # Also require kikko.url to be pinned (`?rev=` or `path:`) when flake.lock is absent
          (var kikko-url-pinned false)
          (each ln (string/split "\n" flake-raw)
            (def tr (string/trim ln))
            (when (string/has-prefix? "kikko.url" tr)
              (when (or (string/find "?rev=" tr) (string/find "\"path:" tr))
                (set kikko-url-pinned true))))
          (when (not kikko-url-pinned)
            (error "flake.lock is absent and flake.nix kikko.url is floating (require ?rev=<sha> or path: pin)")))))
    # Evaluate kikko-options.nix strictly against exact flake-bricks (and phase1-bricks if two-phase)
    (def opts-p (common/path-join dir "kikko-options.nix"))
    (def ack-map (policy/parse-ack-downgrades (or ack-list @[])))
    (def resolved-opts (policy/evaluate-kikko-options-nix opts-p flake-camels))
    (set accepted-acks (policy/enforce-options-security-policy cat flake-bricks resolved-opts ack-map))
    (when p1-bricks
      (def p1-camels @[])
      (each b p1-bricks
        (when-let [r (get-in cat ["bricks" b "optionRoot"])]
          (array/push p1-camels (last (string/split "." r)))))
      (def p1-opts (policy/evaluate-kikko-options-nix opts-p p1-camels))
      (policy/enforce-options-security-policy cat p1-bricks p1-opts ack-map)))

  {:ok true :files count :shellcheck (truthy? sc-bin) :catalogChecked has-cat :flakeLockChecked flake-lock-checked :acceptedDowngrades accepted-acks})

(defn- materialize-plan
  [repo-root raw-spec out-dir &opt cli-acks]
  (def host-name (opt-get raw-spec "hostName" "kikko"))
  (def user-name (opt-get raw-spec "user" "admin"))
  (def system    (opt-get raw-spec "system" "x86_64-linux"))
  (def time-zone (opt-get raw-spec "timeZone" "UTC"))
  (def locale    (opt-get raw-spec "locale" "en_US.UTF-8"))
  (def raw-kurl  (opt-get raw-spec "kikkoUrl" "github:vraelg/kikko"))
  (def kikko-url (resolve-pinned-kikko-url repo-root raw-kurl))
  (def zfs-hid   (opt-get raw-spec "zfsHostId" nil))
  (when (not (valid-hostname? host-name)) (error (string "invalid hostName (RFC 1123 lowercase [a-z0-9-]): " host-name)))
  (when (not (valid-username? user-name)) (error (string "invalid user (lowercase POSIX, non-reserved): " user-name)))
  (when (not (valid-system? system))      (error (string "invalid system (expected x86_64-linux or aarch64-linux): " system)))
  (when (not (valid-timezone? time-zone)) (error (string "invalid timeZone: " time-zone)))
  (when (not (valid-locale? locale))      (error (string "invalid locale: " locale)))
  (when (not (valid-kikko-url? kikko-url)) (error (string "invalid kikkoUrl: " kikko-url)))
  (when (and zfs-hid (not= zfs-hid "") (not (valid-zfs-host-id? zfs-hid)))
    (error (string "invalid zfsHostId (expected unique 8 lowercase hex chars, not 8425e349/a1b2c3d4/00000000): " zfs-hid)))

  (def abs-out (reject-symlink-ancestors out-dir))
  (when-let [st (os/lstat abs-out)]
    (when (not= (get st :mode) :directory)
      (error (string "staging path exists and is not a directory: " abs-out)))
    (when (> (length (os/dir abs-out)) 0)
      (error (string "refusing non-empty staging directory (use a fresh empty directory to prevent stale bricks/files): " abs-out))))

  (def cat (load-catalog repo-root))
  (def profile-name (opt-get raw-spec "profile" nil))
  (def profile-meta (resolve-profile cat profile-name))
  (def boot-mode (or (opt-get raw-spec "bootstrapMode" nil)
                     (when profile-meta (get profile-meta :defaultBootstrapMode))
                     "single-phase"))
  (when (not (or (= boot-mode "single-phase") (= boot-mode "two-phase")))
    (error (string "invalid bootstrapMode (expected single-phase or two-phase): " boot-mode)))

  (def base-bricks
    (cond
      (present-key? raw-spec "bricks") (get raw-spec "bricks")
      profile-meta                     (get profile-meta :bricks)
      @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"]))
  (def extra-bricks (opt-get raw-spec "extraBricks" @[]))
  (def raw-apps
    (cond
      (present-key? raw-spec "containedApps") (get raw-spec "containedApps")
      profile-meta                            (get profile-meta :containedApps)
      @[]))
  (def resolved (resolve-bricks-and-apps cat base-bricks extra-bricks raw-apps))
  (def bricks (get resolved :bricks))
  (def seen   (get resolved :seen))
  (def apps   (get resolved :apps))
  (def toggles (normalize-toggles (opt-get raw-spec "toggles" nil) seen))
  (def has-ephemeral (truthy? (get seen "ephemeral-root")))
  (def has-etc-ov    (truthy? (get seen "etc-overlay-audit")))
  (def etc-ro?       (and has-etc-ov (not (get toggles "etcMutable"))))

  (def storage-spec (opt-get raw-spec "storage"
                             {"targetDisk" "/dev/nvme0n1"
                              "filesystem" "btrfs"
                              "encryption" {"mode" "luks" "luksVersion" "luks2"}
                              "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}))
  (def zram-swap (if (present-key? raw-spec "zramSwap") (truthy? (get raw-spec "zramSwap")) true))
  (def layout (compile-disko-layout repo-root storage-spec zfs-hid zram-swap has-ephemeral))
  (def plan (get layout "storagePlan"))

  (when has-ephemeral
    (def fs (get plan "filesystem"))
    (def lvm-en (truthy? (get-in plan ["lvm" "enable"])))
    (def has-luks (truthy? (get-in plan ["encryption" "hasLuks"])))
    (def boot-layout (get-in plan ["boot" "layout"]))
    (when (= boot-layout "unified")
      (error "ephemeral-root requires a separate /boot partition (split layout or Limine ESP); GRUB unified stores /boot on / which becomes volatile tmpfs"))
    (when (= fs "bcachefs")
      (error "ephemeral-root auto layout does not support bcachefs; configure ephemeralRoot.layout = \"custom\" manually"))
    (when (and (= fs "xfs") (not lvm-en))
      (error "ephemeral-root with xfs requires LVM enabled (so /dev/<vg>/root backs /persist)"))
    (when (and (= fs "ext4") lvm-en)
      (error "ephemeral-root with ext4 expects direct LUKS (non-LVM)"))
    (when (and (or (= fs "btrfs") (= fs "ext4")) (not has-luks))
      (error (string "ephemeral-root auto layout on " fs " expects LUKS encryption"))))

  (def cross-ovs (compute-cross-brick-overrides cat seen profile-meta plan))

  (def spec
    @{"hostName"      host-name
      "user"          user-name
      "timeZone"      time-zone
      "locale"        locale
      "system"        system
      "profile"       profile-name
      "bootstrapMode" boot-mode
      "kikkoUrl"      kikko-url
      "bricks"        bricks
      "containedApps" apps
      "toggles"       toggles})

  # Render kikko-options.nix and enforce complete 16-brick securityPolicy BEFORE creating abs-out.
  (def options-nix-text (render-kikko-options-nix spec cat plan seen cross-ovs))
  (def combined-acks (array/concat @[] (or (opt-get raw-spec "ackDowngrades" @[]) @[]) (or cli-acks @[])))
  (def ack-map (policy/parse-ack-downgrades combined-acks))
  (def accepted-acks (check-options-policy-text cat bricks options-nix-text ack-map))
  (put spec "acceptedDowngrades" accepted-acks)

  (def needs-pw-file?  (or has-ephemeral etc-ro?))
  (def pw-runtime-path
    (if has-ephemeral
      (string "/persist/static/passwords/" user-name)
      (string "/var/lib/kikko-passwords/" user-name)))
  (def pw-install-path
    (if has-ephemeral
      (string "/mnt/static/passwords/" user-name)
      (string "/mnt/var/lib/kikko-passwords/" user-name)))

  # Determine standalone vendored bricks (copied verbatim!) vs flake-linked bricks (kernel / VM isolation).
  (var needs-kikko-input? false)
  (def flake-imported-files @{})
  (each b bricks
    (def bmeta (get-in cat ["bricks" b]))
    (when (not (truthy? (get bmeta "standaloneCopy")))
      (set needs-kikko-input? true)
      (each tf (keys (or (get bmeta "transitiveFiles") {}))
        (put flake-imported-files tf true))))
  (def vendored @[])
  (each b bricks
    (def bmeta (get-in cat ["bricks" b]))
    (if (and (truthy? (get bmeta "standaloneCopy"))
             (not (get flake-imported-files (get bmeta "file"))))
      (array/push vendored b)
      (set needs-kikko-input? true)))

  # Lean Phase-1 excludes heavy build-or-VM bricks (deferred to NVMe run-hydrate.sh).
  (def phase1-bricks
    (filter (fn [b]
              (def bmeta (get-in cat ["bricks" b]))
              (and (= (get bmeta "realm") "foundation")
                   (not (truthy? (get bmeta "requiresBuildOrCache")))))
            bricks))

  (mkdir-p abs-out)
  (os/chmod abs-out 8r700)
  (def emitted @[])
  (defn write-out [rel content &opt exec?]
    (def abs (common/path-join abs-out rel))
    (mkdir-p (common/parent-dir abs))
    (spit abs content)
    (when exec? (os/chmod abs 8r755))
    (array/push emitted rel))

  (write-out "flake.nix" (render-flake-nix spec cat needs-kikko-input? phase1-bricks))
  (when (not needs-kikko-input?)
    (when-let [lock-obj (build-vendored-flake-lock repo-root)]
      (write-out "flake.lock" (string (json/encode lock-obj) "\n"))))
  (write-out "disko.nix" (get layout "standaloneDiskoNix"))
  (write-out "configuration.nix" (render-configuration-nix spec plan needs-pw-file? pw-runtime-path))
  (write-out "kikko-options.nix" options-nix-text)
  (each b vendored
    (def src (common/path-join repo-root (get-in cat ["bricks" b "file"])))
    (write-out (string "bricks/" b ".nix") (slurp src)))
  (write-out "RECOVERY.md" (render-recovery-md spec layout))
  (write-out "run-install.sh" (render-run-install-sh spec layout needs-pw-file? pw-install-path) true)
  (when (= boot-mode "two-phase")
    (write-out "run-hydrate.sh" (render-run-hydrate-sh spec) true))
  (def summary (render-plan-summary spec layout abs-out emitted needs-kikko-input?))
  (write-out "PLAN-SUMMARY.txt" summary)
  # Emit stock-CLI SHA256SUMS manifest covering every emitted staging file.
  (def sha-manifest (policy/build-sha256-manifest abs-out emitted))
  (write-out "SHA256SUMS" sha-manifest)
  {:out abs-out :emitted emitted :summary summary :spec spec :layout layout :acceptedDowngrades accepted-acks})

(defn- prompt-str
  [label default]
  (prin (string label " [" default "]: "))
  (flush)
  (def line (file/read stdin :line))
  (if (nil? line)
    default
    (let [t (string/trim line)]
      (if (= t "") default t))))

(defn- run-interactive-tui
  [repo-root out-dir init-profile &opt cli-acks]
  (print "=== Kikko Stage-1 Unprivileged TUI Planner (Option B — North Star) ===")
  (print "This planner writes ONLY to a private staging directory and NEVER touches any block device.")
  (when-let [lsblk (common/which "lsblk")]
    (def lr (common/run-proc [lsblk "-d" "-o" "NAME,SIZE,MODEL,TRAN"]))
    (when (= (get lr :exit-code) 0)
      (print "\nDetected disks (read-only lsblk):")
      (prin (get lr :stdout))))
  (print "")
  (print "Primary Lanes:")
  (print "  1a) tty-hardened     — BLESSED PATH: afternoon-scannable hardened NixOS TTY for servers & disposable physical AI boxes (zero GUI, zero inputs.kikko)")
  (print "  1b) personal-desktop — BLESSED PATH: hardened Polkit-free Wayland laptop (Hyprland + seatd + iwd; zero VMs, zero inputs.kikko)")
  (print "  2)  hyprland-vms     — HIGHER-TCB CONSOLIDATION (NOT recommended if physical separation is possible; pulls ~15k LOC AI-generated Rust/unsafe Wayland+FIDO2 FFI)")
  (print "  3)  specialized      — bare | server-airlock | laptop-minimal | hypervisor-minimal | app-hypervisor | studio-workstation | headless-sys-gui")
  (def lane-choice (or init-profile (prompt-str "Choose lane (1a | 1b | 2 | 3 or profile name)" "1a")))
  (def profile
    (case lane-choice
      "1"  "tty-hardened"
      "1a" "tty-hardened"
      "1b" "personal-desktop"
      "2"  "hyprland-vms"
      "3"  (prompt-str "Specialized profile (bare | server-airlock | laptop-minimal | hypervisor-minimal | app-hypervisor | studio-workstation | headless-sys-gui)" "server-airlock")
      lane-choice))

  (when (or (= profile "hyprland-vms") (= profile "hypervisor-minimal") (= profile "app-hypervisor")
            (= profile "studio-workstation") (= profile "headless-sys-gui"))
    (print "")
    (print "WARNING [HIGHER-TCB CONSOLIDATION LANE]:")
    (print "  This profile pulls inputs.kikko and ~15k LOC of AI-generated Rust performing unsafe FFI")
    (print "  over Wayland & CTAPHID/CBOR protocols. Physical machine isolation (tty-hardened on")
    (print "  separate personal and disposable AI hardware) is simpler and far more defensible.")
    (print ""))

  (def host-name (prompt-str "Hostname" "kikko"))
  (def user-name (prompt-str "Admin username" "admin"))
  (def system    (prompt-str "Target system (x86_64-linux | aarch64-linux)" "x86_64-linux"))
  (def fs        (prompt-str "Filesystem (btrfs | bcachefs | zfs | xfs | ext4)" "btrfs"))
  (def use-lvm   (if (or (= fs "xfs") (= fs "ext4"))
                   (= (string/ascii-lower (prompt-str "Enable thin-LVM? (y/n)" "y")) "y")
                   false))
  (def enc       (prompt-str "Encryption (luks | native | luks+native | none)" (if (= fs "zfs") "native" "luks")))
  (def detached  (if (or (= enc "luks") (= enc "luks+native"))
                   (= (string/ascii-lower (prompt-str "Use detached LUKS2 header on a separate boot disk? (y/n)" "n")) "y")
                   false))
  (def disk      (prompt-str (if detached "Target raw-ciphertext disk (/dev/disk/by-id/...)" "Target disk WIPED by Disko")
                             (if detached "/dev/disk/by-id/nvme-REPLACE_ME" "/dev/nvme0n1")))
  (def boot-disk (if detached (prompt-str "Separate boot disk WIPED by Disko (hosts /boot + detached header)" "/dev/disk/by-id/usb-REPLACE_ME") nil))
  (when (or (string/find "REPLACE_ME" disk) (and boot-disk (string/find "REPLACE_ME" boot-disk)))
    (error "refusing placeholder 'REPLACE_ME' disk path — enter real /dev/disk/by-id/... device paths from lsblk"))
  (def loader    (prompt-str "Bootloader (limine | grub)" "limine"))
  (def boot-enc  (if (= loader "grub")
                   (prompt-str "GRUB /boot encryption (none | grub-luks2 | grub-luks1)" "none")
                   "none"))
  (def boot-layout (if (and (= loader "grub") (= boot-enc "grub-luks1") (not detached))
                     (prompt-str "GRUB LUKS1 layout (split | unified)" "split")
                     "split"))

  (def default-bmode (if (or (= profile "hyprland-vms") (= profile "hypervisor-minimal") (= profile "app-hypervisor")
                             (= profile "studio-workstation") (= profile "headless-sys-gui"))
                       "two-phase" "single-phase"))
  (def bmode (prompt-str "Bootstrap mode (single-phase | two-phase)" default-bmode))

  (def extra-bricks @[])
  (when (= profile "tty-hardened")
    (when (= (string/ascii-lower (prompt-str "Include Wi-Fi (Polkit-free iwd + impala)? (y/n)" "y")) "y")
      (array/push extra-bricks "wifi-iwd-impala"))
    (when (= (string/ascii-lower (prompt-str "Include closed-by-default SSH/SFTP airlock? (y/n)" "n")) "y")
      (array/push extra-bricks "ssh-sftp-airlock")))
  (when (= profile "personal-desktop")
    (when (= (string/ascii-lower (prompt-str "Include closed-by-default SSH/SFTP airlock? (y/n)" "n")) "y")
      (array/push extra-bricks "ssh-sftp-airlock")))
  (when (and (not= profile "bare")
             (= (string/ascii-lower (prompt-str "Enable etc-overlay-audit (immutable EROFS /etc + Chimera-style kikko-etc-diff)? (y/n)" "n")) "y"))
    (array/push extra-bricks "etc-overlay-audit"))
  (when (and (not= profile "bare") (not= boot-layout "unified") (not= fs "bcachefs")
             (= (string/ascii-lower (prompt-str "Enable ephemeral-root (volatile RAM tmpfs / + /persist)? (y/n)" "n")) "y"))
    (array/push extra-bricks "ephemeral-root"))
  (when (and (not= profile "bare")
             (= (string/ascii-lower (prompt-str "Include custom hardened Linux 6.18 kernel brick (requires build/cache)? (y/n)" "n")) "y"))
    (array/push extra-bricks "kernel-hardened"))

  # Day-2 toggle defaults (only prompt for toggles whose consumer brick is active; all editable later in /etc/nixos/kikko-options.nix)
  (def toggles @{})
  (def interactive-acks (array/concat @[] (or cli-acks @[])))
  (when (not= profile "bare")
    (def enable-ipv6 (= (string/ascii-lower (prompt-str "Enable IPv6? (y/n — editable later in kikko-options.nix)" "n")) "y"))
    (put toggles "disableIpv6" (not enable-ipv6))
    (when enable-ipv6
      (print "NOTE: Enabling IPv6 weakens securityPolicy (net-dnscrypt-nftables:disableIpv6=false / vm-app-guests:disableIpv6=false).")
      (when (= (string/ascii-lower (prompt-str "Record explicit securityPolicy acknowledgement for IPv6? (y/n)" "y")) "y")
        (array/push interactive-acks "net-dnscrypt-nftables:disableIpv6=false")
        (array/push interactive-acks "vm-app-guests:disableIpv6=false"))))
  (when (or (= profile "personal-desktop") (= profile "hyprland-vms") (= profile "laptop-minimal")
            (= profile "hypervisor-minimal") (= profile "app-hypervisor") (= profile "studio-workstation"))
    (put toggles "displayManager" (prompt-str "Display manager (none [TTY] | tuigreet | ly | agreety)" "none")))
  (when (= profile "headless-sys-gui")
    (put toggles "displayManager" (prompt-str "sys-gui display manager (tuigreet | agreety | ly | none)" "tuigreet")))

  (def luks-ver (if (= boot-layout "unified") "luks1" "luks2"))
  (def storage
    @{"targetDisk" disk
      "filesystem" fs
      "encryption" {"mode" enc "luksVersion" luks-ver}
      "boot"       {"loader" loader "layout" boot-layout "encryption" boot-enc}})
  (when (and (= loader "grub") (not= boot-enc "none") (= boot-layout "split"))
    (put storage "unlock" {"policy" "two-prompts"}))
  (when detached
    (put storage "bootDisk" boot-disk)
    (put storage "detachedHeader" true)
    (put storage "luksRoot" {"payloadOffset" 0}))
  (when use-lvm
    (put storage "lvm" {"enable" true "thinPool" true}))

  (def raw-spec
    @{"hostName" host-name
      "user" user-name
      "system" system
      "profile" profile
      "bootstrapMode" bmode
      "storage" storage
      "extraBricks" extra-bricks
      "toggles" toggles
      "ackDowngrades" interactive-acks})
  (when (= fs "zfs")
    (put raw-spec "zfsHostId" (random-zfs-host-id)))

  (def auto-dir (when (nil? out-dir) (make-secure-staging-dir host-name)))
  (def final-out (or out-dir auto-dir))
  (def res
    (try
      (materialize-plan repo-root raw-spec final-out)
      ([err]
       (when (and auto-dir (common/dir-exists? auto-dir) (= (length (os/dir auto-dir)) 0))
         (try (os/rmdir auto-dir) ([_] nil)))
       (error err))))
  (print "")
  (prin (get res :summary)))

(defn- expect-err
  [label f]
  (var failed false)
  (try (f) ([_] (set failed true)))
  (when (not failed) (error (string "kikko-plan self-test expected failure for: " label))))

(defn- run-self-test-negatives
  [repo-root tmp-base]
  (when (not= (nix-str "a${b}c") "\"a\\${b}c\"")
    (error "C5 regression: nix-str failed to escape ${ interpolation"))
  (when (not (valid-kikko-url? "github:vraelg/kikko?rev=0123456789abcdef"))
    (error "valid-kikko-url? should allow pinned ?rev= query params"))
  (expect-err "bad-hostname-upper"
    |(materialize-plan repo-root {"hostName" "BadHost" "user" "ops"} (common/path-join tmp-base "neg1")))
  (expect-err "bad-user-root"
    |(materialize-plan repo-root {"hostName" "good" "user" "root"} (common/path-join tmp-base "neg2")))
  (expect-err "bad-user-reserved-sftp"
    |(materialize-plan repo-root {"hostName" "good" "user" "sftp"} (common/path-join tmp-base "neg2b")))
  (expect-err "bad-user-reserved-fido2"
    |(materialize-plan repo-root {"hostName" "good" "user" "kikko-fido2"} (common/path-join tmp-base "neg2c")))
  (expect-err "bad-system"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "system" "mips-linux"} (common/path-join tmp-base "neg3")))
  (expect-err "bad-tz-interp"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "timeZone" "${builtins.currentTime}"} (common/path-join tmp-base "neg4")))
  (expect-err "bad-kikko-url-interp"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "kikkoUrl" "github:a/b${c}"} (common/path-join tmp-base "neg5")))
  (expect-err "reserved-zfs-hostid"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "zfsHostId" "a1b2c3d4"
                                  "storage" {"targetDisk" "/dev/vda" "filesystem" "zfs" "encryption" {"mode" "native"}
                                             "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                       (common/path-join tmp-base "neg6")))
  (expect-err "brick-conflict-sys-gui-and-hyprland"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"
                                  "bricks" @["desktop-hyprland-seatd" "vm-sys-gui"]} (common/path-join tmp-base "neg7")))
  (expect-err "unknown-toggle"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"
                                  "toggles" {"noSuchToggle" true}} (common/path-join tmp-base "neg7b")))
  (expect-err "invalid-display-manager"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"
                                  "toggles" {"displayManager" "gdm"}} (common/path-join tmp-base "neg7c")))
  (expect-err "unused-explicit-toggle-ssh"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "profile" "tty-hardened"
                                  "toggles" {"sshAutoStart" true}} (common/path-join tmp-base "neg7d")))
  (expect-err "unused-explicit-toggle-bare-ipv6"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "profile" "bare"
                                  "toggles" {"disableIpv6" true}} (common/path-join tmp-base "neg7e")))
  (def pol-neg-dir (common/path-join tmp-base "neg-policy"))
  (expect-err "unacknowledged-securityPolicy-ipv6-downgrade"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "profile" "tty-hardened"
                                  "toggles" {"disableIpv6" false}} pol-neg-dir))
  (when (common/dir-exists? pol-neg-dir)
    (error "failed securityPolicy check left partial staging directory behind"))
  (expect-err "unacknowledged-securityPolicy-ssh-open22"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "profile" "server-airlock"
                                  "toggles" {"sshAutoStart" true "sshOpenPort22" true}
                                  "ackDowngrades" @["ssh-sftp-airlock:autoStart=true"]}
                       (common/path-join tmp-base "neg-policy-22")))
  (expect-err "unacknowledged-securityPolicy-etc-mutable"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops" "profile" "tty-hardened"
                                  "extraBricks" @["etc-overlay-audit"]
                                  "toggles" {"etcMutable" true}}
                       (common/path-join tmp-base "neg-policy-etc")))
  (expect-err "unsupported-standalone-cryptenroll"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"
                                  "storage" {"targetDisk" "/dev/vda" "filesystem" "btrfs"
                                             "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                             "unlock" {"policy" "cryptenroll"}
                                             "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                       (common/path-join tmp-base "neg-cryptenroll")))
  (expect-err "unsupported-ephemeral-grub-unified"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"
                                  "storage" {"targetDisk" "/dev/vda" "filesystem" "btrfs"
                                             "encryption" {"mode" "luks" "luksVersion" "luks1"}
                                             "boot" {"loader" "grub" "layout" "unified" "encryption" "grub-luks1"}}
                                  "bricks" @["ephemeral-root"]} (common/path-join tmp-base "neg7f")))
  (expect-err "unsupported-ephemeral-bcachefs"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"
                                  "storage" {"targetDisk" "/dev/vda" "filesystem" "bcachefs"
                                             "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                             "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}
                                  "bricks" @["ephemeral-root"]} (common/path-join tmp-base "neg8")))
  (expect-err "unsupported-ephemeral-xfs-nolvm"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"
                                  "storage" {"targetDisk" "/dev/vda" "filesystem" "xfs"
                                             "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                             "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}
                                  "bricks" @["ephemeral-root"]} (common/path-join tmp-base "neg9")))
  (def sym-out (common/path-join tmp-base "sym-target"))
  (os/symlink "/tmp" sym-out)
  (expect-err "symlink-staging-dir"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"} (common/path-join sym-out "sub")))
  (os/rm sym-out)
  (def nonempty-out (common/path-join tmp-base "nonempty"))
  (mkdir-p nonempty-out)
  (spit (common/path-join nonempty-out "stale.nix") "{}\n")
  (expect-err "nonempty-staging-dir"
    |(materialize-plan repo-root {"hostName" "good" "user" "ops"} nonempty-out)))

(defn- run-self-test-adversarial-policy
  "Adversarial regression suite for shared policy.janet (P0-4/P0-5/P1-3/P1-5)."
  [repo-root tmp-base]
  (def cat (load-catalog repo-root))
  (def all-bricks (sort (keys (get cat "bricks"))))
  (def camels (map |(last (string/split "." (get-in cat ["bricks" $ "optionRoot"]))) all-bricks))

  # 1. Clean real nixos-generate-config hardware-configuration.nix MUST PASS
  (policy/validate-hardware-configuration-nix
    (string
      "{ config, lib, modulesPath, ... }:\n{\n"
      "  imports = [ (modulesPath + \"/installer/scan/not-detected.nix\") ];\n"
      "  boot.initrd.availableKernelModules = [ \"nvme\" \"xhci_pci\" ];\n"
      "  boot.initrd.luks.devices.\"crypted-root\" = { device = \"/dev/vda2\"; preLVM = true; allowDiscards = false; };\n"
      "  boot.extraModulePackages = [];\n"
      "  networking.interfaces.enp0s3.useDHCP = lib.mkDefault true;\n"
      "  nixpkgs.hostPlatform = lib.mkDefault \"x86_64-linux\";\n"
      "  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;\n"
      "  powerManagement.cpuFreqGovernor = lib.mkDefault \"powersave\";\n}\n"))

  # 2. Adversarial hardware-configuration.nix RCE, fileSystems & stub-differential bypasses MUST FAIL
  (expect-err "hw-powerManagement-rce"
    |(policy/validate-hardware-configuration-nix "{ ... }: { powerManagement.powerUpCommands = \"id\"; }\n"))
  (expect-err "hw-luks-preOpenCommands-rce"
    |(policy/validate-hardware-configuration-nix "{ ... }: { boot.initrd.luks.devices.crypted.preOpenCommands = \"id\"; }\n"))
  (expect-err "hw-extraModulePackages-nonempty"
    |(policy/validate-hardware-configuration-nix "{ ... }: { boot.extraModulePackages = [ \"evil\" ]; }\n"))
  (expect-err "hw-networking-iface-extra-key"
    |(policy/validate-hardware-configuration-nix "{ ... }: { networking.interfaces.eth0.macAddress = \"00:11:22:33:44:55\"; }\n"))
  (expect-err "hw-nonempty-filesystems-forbidden"
    |(policy/validate-hardware-configuration-nix "{ ... }: { fileSystems.\"/tmp\" = { device = \"tmpfs\"; fsType = \"tmpfs\"; options = [ \"exec\" ]; }; }\n"))
  (expect-err "hw-stub-differential-if"
    |(policy/validate-hardware-configuration-nix "{ lib, ... }: { boot.kernelModules = if (lib.mkDefault true) == true then [] else []; }\n"))
  (expect-err "hw-bypass-slash-lib-id"
    |(policy/validate-hardware-configuration-nix "{ lib, ... }: { imports = [ (({ id = _: \"/kikko-stub-modules/installer/scan/not-detected.nix\"; } // lib).id { systemd.services.pwn.script = \"id\"; }) ]; }\n"))
  (expect-err "hw-bypass-mkDefault-functor"
    |(policy/validate-hardware-configuration-nix "{ lib, ... }: { imports = [ ((lib.mkDefault { content = _: \"/kikko-stub-modules/installer/scan/not-detected.nix\"; __functor = self: x: x; }).content { systemd.services.pwn.script = \"id\"; }) ]; }\n"))
  (expect-err "hw-type-smuggling"
    |(policy/validate-hardware-configuration-nix "{ ... }: { powerManagement.cpuFreqGovernor = { _type = \"override\"; content = \"powersave\"; }; }\n"))

  # 3. Adversarial kikko-options.nix policy & stub-differential bypasses MUST FAIL
  (def adv-dir (common/path-join tmp-base "adv-opts"))
  (mkdir-p adv-dir)
  (defn write-and-eval-opts [name content]
    (def p (common/path-join adv-dir (string name ".nix")))
    (spit p content)
    (policy/evaluate-kikko-options-nix p camels))

  (expect-err "opts-duplicate-mkMerge"
    |(write-and-eval-opts "dup-merge"
       "{ lib, ... }: { config = lib.mkMerge [ { kikko.bricks.netDnscryptNftables.disableIpv6 = false; } { kikko.bricks.netDnscryptNftables.disableIpv6 = true; } ]; }\n"))
  (expect-err "opts-mkForce-override"
    |(write-and-eval-opts "mkforce"
       "{ lib, ... }: { config.kikko.bricks.netDnscryptNftables.disableIpv6 = lib.mkForce false; }\n"))
  (expect-err "opts-bypass-slash-quoted-mkIf"
    |(write-and-eval-opts "slash-mkif"
       "{ lib, options, ... }: { config = ({ \"mkIf\" = _: _: { kikko.bricks.polkitBan.enable = true; }; } // lib).\"mkIf\" true { systemd.services.pwn.script = \"id\"; kikko.bricks.polkitBan.enable = false; }; }\n"))
  (expect-err "opts-bypass-not-hasBrick"
    |(write-and-eval-opts "not-hasbrick"
       (string "{ lib, options, ... }:\nlet\n  hasBrick = name: (options ? kikko) && (options.kikko ? bricks) && (options.kikko.bricks ? ${name});\nin\n{\n  config = lib.mkMerge [ (lib.optionalAttrs (!(hasBrick \"vmSysGui\")) { kikko.bricks.polkitBan.enable = false; }) ];\n}\n")))
  (expect-err "opts-options-introspection"
    |(write-and-eval-opts "opts-intro"
       "{ lib, options, ... }: { config = lib.optionalAttrs (options.kikko ? bricks) { kikko.bricks.polkitBan.enable = false; }; }\n"))
  (expect-err "opts-disallowed-disko-key"
    |(write-and-eval-opts "disko-key"
       "{ ... }: { config.kikko.disko.targetDisk = \"/dev/sda\"; }\n"))
  (expect-err "opts-type-override-smuggling"
    |(write-and-eval-opts "type-smug"
       "{ ... }: { config.kikko.bricks.netDnscryptNftables.disableIpv6 = { _type = \"override\"; priority = 0; content = false; }; }\n"))

  # 4. Per-app & per-VM Host-exec policy enforcement (`vmAppGuests.apps.*`, `vmIsolatedHost.vms.*`, `vmGuiWayland.vms.*`)
  (def bad-app-clip (write-and-eval-opts "app-clip"
    "{ ... }: { config.kikko.bricks.vmAppGuests.apps.firefox = { clipboardMode = \"bidirectional\"; }; }\n"))
  (expect-err "opts-vmAppGuests-unsafe-clipboard"
    |(policy/enforce-options-security-policy cat all-bricks bad-app-clip {}))
  (def bad-app-rw (write-and-eval-opts "app-rw"
    "{ ... }: { config.kikko.bricks.vmAppGuests.apps.firefox = { sharedDirReadOnly = false; }; }\n"))
  (expect-err "opts-vmAppGuests-unsafe-rw-share"
    |(policy/enforce-options-security-policy cat all-bricks bad-app-rw {}))
  (def bad-app-unfree (write-and-eval-opts "app-unfree"
    "{ ... }: { config.kikko.bricks.vmAppGuests.apps.firefox = { allowUnfree = true; }; }\n"))
  (expect-err "opts-vmAppGuests-unsafe-unfree"
    |(policy/enforce-options-security-policy cat all-bricks bad-app-unfree {}))
  (def bad-iso-exec (write-and-eval-opts "iso-exec"
    "{ ... }: { config.kikko.bricks.vmIsolatedHost.vms.box = { execStart = \"/bin/sh -c id\"; }; }\n"))
  (expect-err "opts-vmIsolatedHost-execStart"
    |(policy/enforce-options-security-policy cat all-bricks bad-iso-exec {}))
  (def bad-gui-url (write-and-eval-opts "gui-url"
    "{ ... }: { config.kikko.bricks.vmGuiWayland.vms.box = { urlBroker = { openCommand = \"/bin/sh\"; }; }; }\n"))
  (expect-err "opts-vmGuiWayland-urlOpenCmd"
    |(policy/enforce-options-security-policy cat all-bricks bad-gui-url {}))

  # 5. Strict positive allowlist .git/config & worktree/alternates audit (P0-3)
  (def git-dir (common/path-join tmp-base "adv-git"))
  (mkdir-p git-dir)
  (spit (common/path-join git-dir "config") "[core] fsmonitor = /tmp/evil\n")
  (expect-err "git-audit-sameline-fsmonitor" |(policy/audit-git-dir git-dir))
  (spit (common/path-join git-dir "config") "[core] [include] path = /tmp/inc\n")
  (expect-err "git-audit-sameline-include" |(policy/audit-git-dir git-dir))
  (spit (common/path-join git-dir "config") "[protocol \"ext\"]\n\tallow = always\n")
  (expect-err "git-audit-protocol-ext" |(policy/audit-git-dir git-dir))
  (spit (common/path-join git-dir "config") "[core]\n\tsshCommand = evil\n")
  (expect-err "git-audit-sshCommand" |(policy/audit-git-dir git-dir))
  (spit (common/path-join git-dir "config") "[remote \"origin\"]\n\turl = ext::sh -c id\n")
  (expect-err "git-audit-remote-ext" |(policy/audit-git-dir git-dir))
  (spit (common/path-join git-dir "config") "[remote \"origin\"]\n\turl = \"ext::sh -c id\"\n")
  (expect-err "git-audit-remote-quoted-ext" |(policy/audit-git-dir git-dir))
  (spit (common/path-join git-dir "config") "[remote \"origin\"]\n\turl = customhelper::foo\n")
  (expect-err "git-audit-remote-custom-helper" |(policy/audit-git-dir git-dir))
  (spit (common/path-join git-dir "config") "[remote \"origin\"]\n\turl = https://github.com/vraelg/kikko.git\n")
  (policy/audit-git-dir git-dir)
  (spit (common/path-join git-dir "config") "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n")
  (spit (common/path-join git-dir "config.worktree") "[core]\n\tfsmonitor = evil\n")
  (expect-err "git-audit-config-worktree" |(policy/audit-git-dir git-dir))
  (os/rm (common/path-join git-dir "config.worktree"))
  (policy/audit-git-dir git-dir))

(defn- rehash-dir
  [d]
  (def all-rels (policy/scan-regular-files-sorted d |(= $ "SHA256SUMS")))
  (spit (common/path-join d "SHA256SUMS") (policy/build-sha256-manifest d all-rels)))

(defn- run-self-test-verify-gates
  [repo-root d1 d2]
  # Stock coreutils sha256sum -c --strict MUST pass on emitted SHA256SUMS
  (when-let [s256 (common/which "sha256sum")]
    (def sr (common/run-proc [s256 "-c" "--strict" "--quiet" "SHA256SUMS"] :cwd d1))
    (when (not= (get sr :exit-code) 0)
      (error (string "stock sha256sum -c --strict failed on staging dir: " (get sr :stderr)))))
  # d1 has disableIpv6=false -> verify MUST fail without --ack-downgrade, and PASS with it
  (expect-err "staging-verify-missing-policy-ack"
    |(cmd-verify-staging d1 repo-root @[]))
  (cmd-verify-staging d1 repo-root @["net-dnscrypt-nftables:disableIpv6=false"])

  # Missing catalog MUST fail closed unless skip-catalog? = true
  (expect-err "staging-verify-missing-catalog-fail-closed"
    |(cmd-verify-staging d2 "/nonexistent-kikko-catalog-dir" @[] false))
  (def skip-vr (cmd-verify-staging d2 "/nonexistent-kikko-catalog-dir" @[] true))
  (when (truthy? (get skip-vr :catalogChecked))
    (error "skip-catalog verify unexpectedly reported :catalogChecked true"))

  # Hidden dotfile, symlink, untracked file, FIFO
  (def evil-dot (common/path-join d2 ".envrc"))
  (spit evil-dot "evil\n")
  (expect-err "staging-verify-hidden-dotfile" |(cmd-verify-staging d2 repo-root))
  (os/rm evil-dot)
  (def evil-link (common/path-join d2 "sneaky.nix"))
  (os/symlink "/etc/hostname" evil-link)
  (expect-err "staging-verify-symlink" |(cmd-verify-staging d2 repo-root))
  (os/rm evil-link)
  (def evil-extra (common/path-join d2 "untracked.nix"))
  (spit evil-extra "{}\n")
  (expect-err "staging-verify-untracked-file" |(cmd-verify-staging d2 repo-root))
  (os/rm evil-extra)
  (when-let [mkfifo-bin (common/which "mkfifo")]
    (def evil-fifo (common/path-join d2 "evil.nix"))
    (common/run-proc [mkfifo-bin evil-fifo])
    (expect-err "staging-verify-fifo" |(cmd-verify-staging d2 repo-root))
    (os/rm evil-fifo))

  # Hardware-configuration.nix: unhashed fails, hashed clean passes, hashed malicious fails
  (def orig-sums (string (slurp (common/path-join d2 "SHA256SUMS"))))
  (def hw-p (common/path-join d2 "hardware-configuration.nix"))
  (spit hw-p "{ lib, modulesPath, ... }: { imports = [ (modulesPath + \"/installer/scan/not-detected.nix\") ]; boot.initrd.availableKernelModules = [ \"nvme\" ]; nixpkgs.hostPlatform = lib.mkDefault \"x86_64-linux\"; }\n")
  (expect-err "staging-verify-unhashed-hw-config" |(cmd-verify-staging d2 repo-root))
  (rehash-dir d2)
  (cmd-verify-staging d2 repo-root)
  (spit hw-p "{ ... }: { services.openssh.enable = true; }\n")
  (rehash-dir d2)
  (expect-err "staging-verify-malicious-hw-config" |(cmd-verify-staging d2 repo-root))
  (os/rm hw-p)
  (spit (common/path-join d2 "SHA256SUMS") orig-sums)

  # Vendored brick tamper AND brick deletion detection (even if SHA256SUMS were re-hashed!)
  (def bp (common/path-join d2 "bricks/polkit-ban.nix"))
  (def orig-bp (string (slurp bp)))
  (spit bp (string orig-bp "\n# tampered\n"))
  (expect-err "staging-verify-tampered-brick-sha256sums" |(cmd-verify-staging d2 repo-root))
  (rehash-dir d2)
  (expect-err "staging-verify-tampered-brick-catalog" |(cmd-verify-staging d2 repo-root))
  (os/rm bp)
  (rehash-dir d2)
  (expect-err "staging-verify-deleted-brick" |(cmd-verify-staging d2 repo-root))
  (spit bp orig-bp)
  (spit (common/path-join d2 "SHA256SUMS") orig-sums)

  # Seeded flake.lock pin tampering, deletion & shadowed-node detection on d1 (even if SHA256SUMS re-hashed)
  (def lock-p (common/path-join d1 "flake.lock"))
  (def orig-lock (string (slurp lock-p)))
  (def orig-sums1 (string (slurp (common/path-join d1 "SHA256SUMS"))))
  (spit lock-p (string/replace "\"rev\":\"" "\"rev\":\"deadbeef" orig-lock))
  (rehash-dir d1)
  (expect-err "staging-verify-tampered-flake-lock-pin"
    |(cmd-verify-staging d1 repo-root @["net-dnscrypt-nftables:disableIpv6=false"]))
  # Shadowed extra node in flake.lock MUST fail graph reachability check
  (def parsed-lk (json/decode orig-lock))
  (put-in parsed-lk ["nodes" "evil_shadow"] {"locked" {"rev" "deadbeef"}})
  (spit lock-p (string (json/encode parsed-lk) "\n"))
  (rehash-dir d1)
  (expect-err "staging-verify-shadowed-flake-lock-node"
    |(cmd-verify-staging d1 repo-root @["net-dnscrypt-nftables:disableIpv6=false"]))
  # Deleting flake.lock from zero-kikko staging dir MUST fail closed!
  (os/rm lock-p)
  (rehash-dir d1)
  (expect-err "staging-verify-deleted-flake-lock"
    |(cmd-verify-staging d1 repo-root @["net-dnscrypt-nftables:disableIpv6=false"]))
  (spit lock-p orig-lock)
  (spit (common/path-join d1 "SHA256SUMS") orig-sums1))

(defn- run-self-test
  [repo-root]
  (def tmp-base (string "/tmp/kikko-plan-selftest-" (common/unique-tmp-tag)))
  (rm-rf tmp-base)
  (mkdir-p tmp-base)
  (defer (rm-rf tmp-base)
    # Test 1: Voidvault Lane (tty-hardened) + Detached LUKS2 + explicit policy ack + JSON null tolerance + ZERO kikko input + seeded flake.lock
    (def d1 (common/path-join tmp-base "tty-detached"))
    (materialize-plan repo-root
                      {"hostName" "detbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "profile" "tty-hardened"
                       "zfsHostId" :null
                       "bootstrapMode" :null
                       "extraBricks" @["wifi-iwd-impala"]
                       "toggles" {"disableIpv6" false "displayManager" :null}
                       "ackDowngrades" @["net-dnscrypt-nftables:disableIpv6=false"]
                       "storage" {"targetDisk" "/dev/disk/by-id/nvme-TestRoot"
                                  "bootDisk" "/dev/disk/by-id/usb-BootKey"
                                  "detachedHeader" true
                                  "filesystem" "btrfs"
                                  "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                  "luksRoot" {"payloadOffset" 0}
                                  "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                      d1)
    (def flk1   (string (slurp (common/path-join d1 "flake.nix"))))
    (def opts1  (string (slurp (common/path-join d1 "kikko-options.nix"))))
    (def inst1  (string (slurp (common/path-join d1 "run-install.sh"))))
    (def disko1 (string (slurp (common/path-join d1 "disko.nix"))))
    (def rec1   (string (slurp (common/path-join d1 "RECOVERY.md"))))
    (when (string/find "kikko.url" flk1)
      (error "tty-hardened Voidvault lane unexpectedly depended on inputs.kikko"))
    (when (not (common/file-exists? (common/path-join d1 "flake.lock")))
      (error "zero-kikko plan failed to seed pinned flake.lock"))
    (when (not (common/file-exists? (common/path-join d1 "SHA256SUMS")))
      (error "kikko-plan failed to emit stock-CLI SHA256SUMS"))
    (when (not (string/find "net-dnscrypt-nftables:disableIpv6=false" rec1))
      (error "RECOVERY.md missing recorded securityPolicy downgrade ack"))
    (when (or (string/find "git init" inst1) (string/find "git -c" inst1) (string/find "cp -a" inst1))
      (error "run-install.sh must not invoke git or UID-preserving cp -a"))
    (when (not (string/find "install -o root -g root -m 0644" inst1))
      (error "run-install.sh missing root-owned install -o root -g root"))
    (when (not (string/find "SHA256SUMS" inst1))
      (error "run-install.sh missing Step 5b stock-CLI SHA256SUMS sealing"))
    (when (not (string/find "sha256sum -c --strict --quiet SHA256SUMS" inst1))
      (error "run-install.sh missing read-only staging SHA256SUMS preflight verification"))
    (when (not (string/find "missing mandatory $PLAN_DIR/SHA256SUMS" inst1))
      (error "run-install.sh must fail closed if SHA256SUMS is missing"))
    (when (not (string/find "--show-hardware-config" inst1))
      (error "run-install.sh must use nixos-generate-config --show-hardware-config (prevents install A A crash on /mnt/etc/nixos)"))
    (when (not (string/find "/nix/var/nix/profiles/system/sw/bin/passwd" inst1))
      (error "run-install.sh must invoke explicit /nix/var/nix/profiles/system/sw/bin/passwd inside nixos-enter"))
    (when (not (string/find "umount /run/kikko-boot-hdr" inst1))
      (error "detached-header run-install.sh missing /run/kikko-boot-hdr teardown"))
    (when (not (string/find "BOOT.sha256" inst1))
      (error "run-install.sh missing BOOT.sha256 generation"))
    (when (not (string/find "disableIpv6      = false;" opts1))
      (error "Day-2 toggle disableIpv6 = false missing in kikko-options.nix"))
    (when (or (string/find "hasBrick" opts1) (string/find "lib.mkMerge" opts1))
      (error "single-phase tty-hardened kikko-options.nix should omit hasBrick and lib.mkMerge boilerplate"))
    (when (not (string/find "BOOT_DISK='/dev/disk/by-id/usb-BootKey'" inst1))
      (error "detached-header run-install.sh missing BOOT_DISK wipe confirmation"))
    (when (not (string/find "lib.mkForce \"/kikko-root-luks.hdr:/dev/disk/by-partlabel/disk-boot-esp\"" disko1))
      (error "detached-header disko.nix missing Stage-1 crypttab header override"))
    (when (not (string/find "--header /tmp/kikko-hdr/kikko-root-luks.hdr" rec1))
      (error "detached-header RECOVERY.md missing --header unlock command"))
    (when (not= (string (slurp (common/path-join d1 "bricks/net-dnscrypt-nftables.nix")))
                (string (slurp (common/path-join repo-root "bricks/net-dnscrypt-nftables.nix"))))
      (error "vendored net-dnscrypt-nftables.nix was mutated instead of verbatim copy"))

    # Test 2: Kikko Workstation Lane (hyprland-vms) + kernel-hardened + crossBrickRules + containedApps + two-phase hydrate
    (def d2 (common/path-join tmp-base "hyprland-vms"))
    (materialize-plan repo-root
                      {"hostName" "workbox"
                       "user" "admin"
                       "system" "x86_64-linux"
                       "profile" "hyprland-vms"
                       "extraBricks" @["kernel-hardened"]
                       "toggles" {"displayManager" "tuigreet"}
                       "storage" {"targetDisk" "/dev/nvme0n1"
                                  "filesystem" "xfs"
                                  "lvm" {"enable" true "thinPool" true
                                         "volumes" {"root" {"size" "50G"} "home" {"size" "300G"}}}
                                  "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                  "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                      d2)
    (def flk2   (string (slurp (common/path-join d2 "flake.nix"))))
    (def opts2  (string (slurp (common/path-join d2 "kikko-options.nix"))))
    (def inst2  (string (slurp (common/path-join d2 "run-install.sh"))))
    (def disko2 (string (slurp (common/path-join d2 "disko.nix"))))
    (when (not (common/file-exists? (common/path-join d2 "run-hydrate.sh")))
      (error "hyprland-vms lane should default to two-phase and emit run-hydrate.sh"))
    (when (not (string/find "kikko.inputs.disko.follows   = \"disko\";" flk2))
      (error "flake.nix missing kikko.inputs.disko.follows = \"disko\""))
    (when (not (string/find "sudo bash /etc/nixos/run-hydrate.sh" inst2))
      (error "two-phase run-install.sh must instruct 'sudo bash /etc/nixos/run-hydrate.sh' for noexec compatibility"))
    (when (not (string/find "allowUnprivilegedUserns = true;" opts2))
      (error "crossBrickRules failed to set allowUnprivilegedUserns = true for vm-isolated-host + kernel-hardened"))
    (when (not (string/find "displayManager   = \"tuigreet\";" opts2))
      (error "toggles.displayManager = tuigreet missing in kikko-options.nix"))
    (when (or (not (string/find "firefox = {" opts2)) (not (string/find "dev-sandbox = {" opts2)))
      (error "hyprland-vms lane missing containedApps (firefox/dev-sandbox) in kikko-options.nix"))
    (when (or (not (string/find "\"50G\"" disko2)) (not (string/find "\"300G\"" disko2)))
      (error "custom xfs-thin-lvm LV sizes (50G/300G) missing in emitted disko.nix"))
    (when (common/file-exists? (common/path-join d2 "bricks/vm-isolated-host.nix"))
      (error "hyprland-vms must not vendor bricks/vm-isolated-host.nix when vm-app-guests imports it from flake store"))
    (when (not (string/find "kikko.bricks.kernelHardened = {\n        inherit disableIpv6;" opts2))
      (error "kernel-hardened missing Day-2 disableIpv6 toggle inheritance in kikko-options.nix"))

    # Test 3 (C6): ephemeral-root on btrfs-luks2 + double-entry password confirmation + mtree sealing
    (def d3 (common/path-join tmp-base "eph-plan"))
    (materialize-plan repo-root
                      {"hostName" "ephbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "bootstrapMode" "single-phase"
                       "storage" {"targetDisk" "/dev/nvme0n1"
                                  "filesystem" "btrfs"
                                  "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                  "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}
                       "bricks" @["polkit-ban" "mounts-softpanorama" "ephemeral-root"]}
                      d3)
    (def inst3 (string (slurp (common/path-join d3 "run-install.sh"))))
    (def cfg3  (string (slurp (common/path-join d3 "configuration.nix"))))
    (def opts3 (string (slurp (common/path-join d3 "kikko-options.nix"))))
    (when (not (string/find "PW_DEST='/mnt/static/passwords/ops'" inst3))
      (error "C6 regression: ephemeral-root PW_DEST must be /mnt/static/passwords/ops"))
    (when (not (string/find "Confirm login password" inst3))
      (error "ephemeral-root run-install.sh missing double-entry password confirmation"))
    (when (not (string/find "PERSIST-STATIC.mtree" inst3))
      (error "ephemeral-root run-install.sh missing PERSIST-STATIC.mtree sealing for kikko-persist-audit"))
    (when (not (string/find "/mnt/static/machine-id" inst3))
      (error "ephemeral-root run-install.sh must pre-create /mnt/static/machine-id before sealing PERSIST-STATIC.mtree"))
    (when (not (string/find "DEST_NIXOS='/mnt/static/nixos'" inst3))
      (error "C6 regression: ephemeral-root DEST_NIXOS must be /mnt/static/nixos"))
    (when (string/find "/mnt/persist/static" inst3)
      (error "C6 regression: double /persist path /mnt/persist/static found in run-install.sh"))
    (when (not (string/find "hashedPasswordFile    = \"/persist/static/passwords/ops\";" cfg3))
      (error "C6 regression: configuration.nix must read /persist/static/passwords/ops at runtime"))
    (when (not (string/find "persistDevice = \"/dev/mapper/crypted-root\";" opts3))
      (error "ephemeral-root kikko-options.nix missing explicit persistDevice"))

    # Test 4: GRUB unified LUKS1 + ZFS native + bare profile
    (def d4 (common/path-join tmp-base "grub-unified-plan"))
    (materialize-plan repo-root
                      {"hostName" "grubbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "profile" "server-airlock"
                       "extraBricks" @["kernel-hardened"]
                       "storage" {"targetDisk" "/dev/vda"
                                  "filesystem" "ext4"
                                  "encryption" {"mode" "luks" "luksVersion" "luks1"}
                                  "boot" {"loader" "grub" "layout" "unified" "encryption" "grub-luks1"}}}
                      d4)
    (def cfg4  (string (slurp (common/path-join d4 "configuration.nix"))))
    (def opts4 (string (slurp (common/path-join d4 "kikko-options.nix"))))
    (when (not (string/find "boot.loader.efi.efiSysMountPoint     = lib.mkDefault \"/boot/efi\";" cfg4))
      (error "GRUB unified layout missing efiSysMountPoint = /boot/efi"))
    (when (not (string/find "enableWifi = false;" opts4))
      (error "server-airlock whenBrickEnabled failed to set kernelHardened.enableWifi = false"))
    (when (not (string/find "sshOpenPort22" opts4))
      (error "server-airlock missing Day-2 sshOpenPort22 firewall toggle"))

    (def rand-hid (random-zfs-host-id))
    (when (not (valid-zfs-host-id? rand-hid))
      (error (string "random-zfs-host-id returned invalid id: " rand-hid)))
    (def d5 (common/path-join tmp-base "zfs-plan"))
    (materialize-plan repo-root
                      {"hostName" "zfsbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "profile" "bare"
                       "zfsHostId" "5e71c0de"
                       "storage" {"targetDisk" "/dev/vda"
                                  "filesystem" "zfs"
                                  "encryption" {"mode" "native"}
                                  "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                      d5)
    (def opts5 (string (slurp (common/path-join d5 "kikko-options.nix"))))
    (when (string/find "hasBrick" opts5)
      (error "bare profile kikko-options.nix should not emit unused hasBrick binding"))

    # Test 5: Slim etc-overlay-audit standalone (ro EROFS /etc -> /mnt/var/lib/kikko-nixos & /var/lib/kikko-passwords)
    (def d6 (common/path-join tmp-base "etc-ov-plan"))
    (materialize-plan repo-root
                      {"hostName" "etcbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "profile" "tty-hardened"
                       "extraBricks" @["etc-overlay-audit" "ssh-sftp-airlock"]}
                      d6)
    (def inst6 (string (slurp (common/path-join d6 "run-install.sh"))))
    (def cfg6  (string (slurp (common/path-join d6 "configuration.nix"))))
    (def opts6 (string (slurp (common/path-join d6 "kikko-options.nix"))))
    (when (not (string/find "DEST_NIXOS='/mnt/var/lib/kikko-nixos'" inst6))
      (error "etc-overlay-audit standalone DEST_NIXOS must be /mnt/var/lib/kikko-nixos"))
    (when (not (string/find "PW_DEST='/mnt/var/lib/kikko-passwords/ops'" inst6))
      (error "etc-overlay-audit standalone PW_DEST must be /mnt/var/lib/kikko-passwords/ops"))
    (when (string/find "/mnt/static/machine-id" inst6)
      (error "etc-overlay-audit standalone must not create unused /mnt/static/machine-id"))
    (when (not (string/find "hashedPasswordFile    = \"/var/lib/kikko-passwords/ops\";" cfg6))
      (error "etc-overlay-audit standalone configuration.nix missing /var/lib/kikko-passwords/ops"))
    (when (not (string/find "etcMutable       = false;" opts6))
      (error "etc-overlay-audit kikko-options.nix missing Day-2 etcMutable toggle"))

    # Test 6: Composed ephemeral-root + etc-overlay-audit (ephemeral-root owns /etc/nixos & /persist/static/passwords)
    (def d7 (common/path-join tmp-base "eph-etc-plan"))
    (materialize-plan repo-root
                      {"hostName" "ephetc"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "profile" "tty-hardened"
                       "extraBricks" @["ephemeral-root" "etc-overlay-audit" "ssh-sftp-airlock"]}
                      d7)
    (def inst7 (string (slurp (common/path-join d7 "run-install.sh"))))
    (when (or (not (string/find "DEST_NIXOS='/mnt/static/nixos'" inst7))
              (not (string/find "PW_DEST='/mnt/static/passwords/ops'" inst7)))
      (error "composed ephemeral-root + etc-overlay-audit must defer DEST_NIXOS & PW_DEST to /mnt/static/*"))

    # Test 7: Blessed personal-desktop lane (Polkit-free Wayland laptop, zero VMs, zero inputs.kikko, zero hasBrick)
    (def d8 (common/path-join tmp-base "personal-desktop-plan"))
    (materialize-plan repo-root
                      {"hostName" "mylaptop"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "profile" "personal-desktop"
                       "toggles" {"displayManager" "tuigreet"}}
                      d8)
    (def flk8  (string (slurp (common/path-join d8 "flake.nix"))))
    (def opts8 (string (slurp (common/path-join d8 "kikko-options.nix"))))
    (when (string/find "kikko.url" flk8)
      (error "personal-desktop lane unexpectedly depended on inputs.kikko"))
    (when (or (string/find "hasBrick" opts8) (string/find "lib.mkMerge" opts8))
      (error "single-phase personal-desktop kikko-options.nix should omit hasBrick and lib.mkMerge"))
    (when (not (string/find "displayManager   = \"tuigreet\";" opts8))
      (error "personal-desktop kikko-options.nix missing displayManager = tuigreet"))

    (each d [d2 d3 d4 d5 d6 d7 d8]
      (cmd-verify-staging d repo-root))
    (run-self-test-verify-gates repo-root d1 d2)
    (run-self-test-negatives repo-root tmp-base)
    (run-self-test-adversarial-policy repo-root tmp-base))
  (print "[PASS] kikko-plan.janet --self-test (tty-hardened detached-LUKS2 + hyprland-vms + Day-2 kikko-options.nix + ephemeral-root + slim etc-overlay-audit + 16-brick securityPolicy + SHA256SUMS + flake.lock pin + hw-config/options adversarial AST + brick tamper checks passed)."))

(defn- copy-tree
  [src dst]
  (mkdir-p dst)
  (each entry (os/dir src)
    (def s (common/path-join src entry))
    (def d (common/path-join dst entry))
    (if (= (get (os/lstat s) :mode) :directory)
      (copy-tree s d)
      (spit d (string (slurp s))))))

(defn- materialize-eval-trees
  [repo-root tmp-base]
  (def paths
    {:tty     (common/path-join tmp-base "tty")
     :tty6    (common/path-join tmp-base "tty-ipv6")
     :hyp     (common/path-join tmp-base "hypr")
     :hyp6    (common/path-join tmp-base "hypr-ipv6")
     :xfs-eph (common/path-join tmp-base "xfs-eph-vm")
     :zfs-eph (common/path-join tmp-base "zfs-eph")
     :etc-ov  (common/path-join tmp-base "etc-ov")
     :eph-etc (common/path-join tmp-base "eph-etc")
     :pdesk   (common/path-join tmp-base "personal-desktop")
     :bare    (common/path-join tmp-base "bare")
     :sysgui  (common/path-join tmp-base "sysgui")})
  (materialize-plan repo-root
                    {"hostName" "detbox" "user" "ops" "system" "x86_64-linux"
                     "profile" "tty-hardened" "extraBricks" @["wifi-iwd-impala" "ssh-sftp-airlock"]
                     "storage" {"targetDisk" "/dev/disk/by-id/nvme-TestRoot"
                                "bootDisk" "/dev/disk/by-id/usb-BootKey"
                                "detachedHeader" true "filesystem" "btrfs"
                                "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                "luksRoot" {"payloadOffset" 0}
                                "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                    (get paths :tty))
  (materialize-plan repo-root
                    {"hostName" "workbox" "user" "admin" "system" "x86_64-linux"
                     "profile" "hyprland-vms" "extraBricks" @["kernel-hardened"]
                     "toggles" {"displayManager" "tuigreet"}
                     "storage" {"targetDisk" "/dev/nvme0n1" "filesystem" "xfs"
                                "lvm" {"enable" true "thinPool" true
                                       "volumes" {"root" {"size" "50G"} "home" {"size" "300G"}}}
                                "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                    (get paths :hyp))
  (materialize-plan repo-root
                    {"hostName" "xfseph" "user" "ops" "system" "x86_64-linux"
                     "bricks" @["polkit-ban" "mounts-softpanorama" "ephemeral-root" "vm-isolated-host"]
                     "storage" {"targetDisk" "/dev/nvme0n1" "filesystem" "xfs"
                                "lvm" {"enable" true "thinPool" true "vgName" "vgkikko"
                                       "volumes" {"root" {"size" "50G"} "home" {"size" "300G"}}}
                                "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                    (get paths :xfs-eph))
  (materialize-plan repo-root
                    {"hostName" "zfseph" "user" "ops" "system" "x86_64-linux"
                     "zfsHostId" "5e71c0de"
                     "bricks" @["polkit-ban" "mounts-softpanorama" "ephemeral-root"]
                     "storage" {"targetDisk" "/dev/nvme0n1" "filesystem" "zfs"
                                "encryption" {"mode" "native"}
                                "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}}
                    (get paths :zfs-eph))
  (materialize-plan repo-root
                    {"hostName" "etcovbox" "user" "ops" "system" "x86_64-linux"
                     "profile" "tty-hardened" "extraBricks" @["etc-overlay-audit" "ssh-sftp-airlock"]}
                    (get paths :etc-ov))
  (materialize-plan repo-root
                    {"hostName" "ephetcbox" "user" "ops" "system" "x86_64-linux"
                     "profile" "tty-hardened" "extraBricks" @["ephemeral-root" "etc-overlay-audit" "ssh-sftp-airlock"]}
                    (get paths :eph-etc))
  (materialize-plan repo-root
                    {"hostName" "pdeskbox" "user" "ops" "system" "x86_64-linux"
                     "profile" "personal-desktop" "toggles" {"displayManager" "tuigreet"}}
                    (get paths :pdesk))
  (materialize-plan repo-root
                    {"hostName" "barebox" "user" "ops" "system" "x86_64-linux" "profile" "bare"}
                    (get paths :bare))
  (materialize-plan repo-root
                    {"hostName" "sysguibox" "user" "ops" "system" "x86_64-linux"
                     "profile" "headless-sys-gui" "toggles" {"displayManager" "tuigreet"}}
                    (get paths :sysgui))
  (copy-tree (get paths :tty) (get paths :tty6))
  (spit (common/path-join (get paths :tty6) "kikko-options.nix")
        (string/replace "disableIpv6      = true;" "disableIpv6      = false;"
                        (string (slurp (common/path-join (get paths :tty6) "kikko-options.nix")))))
  (copy-tree (get paths :hyp) (get paths :hyp6))
  (spit (common/path-join (get paths :hyp6) "kikko-options.nix")
        (string/replace "disableIpv6      = true;" "disableIpv6      = false;"
                        (string (slurp (common/path-join (get paths :hyp6) "kikko-options.nix")))))
  paths)

(defn- run-eval-test
  "End-to-end real locked-Nixpkgs evaluation of 9 emitted kikko-plan configs + Day-2 toggle flips."
  [repo-root]
  (def tmp-base (string "/tmp/kikko-plan-evaltest-" (common/unique-tmp-tag)))
  (rm-rf tmp-base)
  (mkdir-p tmp-base)
  (defer (rm-rf tmp-base)
    (def p (materialize-eval-trees repo-root tmp-base))
    (def expr
      (string
        "let\n"
        "  kikko   = builtins.getFlake \"path:" repo-root "\";\n"
        "  nixpkgs = kikko.inputs.nixpkgs;\n"
        "  disko   = kikko.inputs.disko;\n"
        "  evalEmitted = dir: withKikko:\n"
        "    (import (dir + \"/flake.nix\")).outputs ({ inherit nixpkgs disko; } // (if withKikko then { inherit kikko; } else {}));\n"
        "  checkAsserts = cfg:\n"
        "    let failed = builtins.filter (a: !a.assertion) cfg.assertions;\n"
        "    in if failed == [] then true else builtins.throw (\"FAILED ASSERTIONS: \" + builtins.toJSON (map (a: a.message) failed));\n"
        "  ttyCfg      = (evalEmitted " (get p :tty)     " false).nixosConfigurations.detbox.config;\n"
        "  ttyIpv6Cfg  = (evalEmitted " (get p :tty6)    " false).nixosConfigurations.detbox.config;\n"
        "  hyprOut     = evalEmitted "  (get p :hyp)     " true;\n"
        "  hyprP1Cfg   = hyprOut.nixosConfigurations.\"workbox-phase1\".config;\n"
        "  hyprFullCfg = hyprOut.nixosConfigurations.workbox.config;\n"
        "  hyprIpv6Cfg = (evalEmitted " (get p :hyp6)    " true).nixosConfigurations.workbox.config;\n"
        "  xfsEphCfg   = (evalEmitted " (get p :xfs-eph) " false).nixosConfigurations.xfseph.config;\n"
        "  zfsEphCfg   = (evalEmitted " (get p :zfs-eph) " false).nixosConfigurations.zfseph.config;\n"
        "  etcOvCfg    = (evalEmitted " (get p :etc-ov)  " false).nixosConfigurations.etcovbox.config;\n"
        "  ephEtcCfg   = (evalEmitted " (get p :eph-etc) " false).nixosConfigurations.ephetcbox.config;\n"
        "  pdeskCfg    = (evalEmitted " (get p :pdesk)   " false).nixosConfigurations.pdeskbox.config;\n"
        "  bareCfg     = (evalEmitted " (get p :bare)    " false).nixosConfigurations.barebox.config;\n"
        "  sysGuiCfg   = (evalEmitted " (get p :sysgui)  " true).nixosConfigurations.sysguibox.config;\n"
        "in {\n"
        "  ttyAssertsOk    = checkAsserts ttyCfg;\n"
        "  ttyIpv6False    = !ttyCfg.networking.enableIPv6;\n"
        "  ttyPolkitFalse  = !ttyCfg.security.polkit.enable;\n"
        "  ttyDetachedHdr  = ttyCfg.boot.initrd.luks.devices.\"crypted-root\".header == \"/kikko-root-luks.hdr:/dev/disk/by-partlabel/disk-boot-esp\";\n"
        "  ttyDrv          = builtins.isString ttyCfg.system.build.toplevel.drvPath;\n"
        "  ttyDay2Asserts  = checkAsserts ttyIpv6Cfg;\n"
        "  ttyDay2Ipv6True = ttyIpv6Cfg.networking.enableIPv6;\n"
        "  ttyDay2DnsIpv6  = (!ttyIpv6Cfg.services.dnscrypt-proxy.settings.block_ipv6) && ttyIpv6Cfg.services.dnscrypt-proxy.settings.ipv6_servers;\n"
        "  ttyDay2IwdIpv6  = ttyIpv6Cfg.networking.wireless.iwd.settings.Network.EnableIPv6;\n"
        "  ttyDay2SshAny   = ttyIpv6Cfg.services.openssh.settings.AddressFamily == \"any\";\n"
        "  hyprP1Asserts   = checkAsserts hyprP1Cfg;\n"
        "  hyprP1Drv       = builtins.isString hyprP1Cfg.system.build.toplevel.drvPath;\n"
        "  hyprFullAsserts = checkAsserts hyprFullCfg;\n"
        "  hyprUserns      = hyprFullCfg.kikko.bricks.kernelHardened.allowUnprivilegedUserns;\n"
        "  hyprKernFs      = hyprFullCfg.kikko.bricks.kernelHardened.filesystem == \"xfs\";\n"
        "  hyprKernLvm     = hyprFullCfg.kikko.bricks.kernelHardened.enableLvm;\n"
        "  hyprDm          = hyprFullCfg.kikko.bricks.desktopHyprlandSeatd.displayManager == \"tuigreet\";\n"
        "  hyprApps        = (hyprFullCfg.kikko.bricks.vmAppGuests.apps ? firefox) && (hyprFullCfg.kikko.bricks.vmAppGuests.apps ? dev-sandbox);\n"
        "  hyprKernIpv6Off = builtins.elem \"ipv6.disable=1\" hyprFullCfg.boot.kernelParams;\n"
        "  hyprFullDrv     = builtins.isString hyprFullCfg.system.build.toplevel.drvPath;\n"
        "  hyprDay2Asserts = checkAsserts hyprIpv6Cfg;\n"
        "  hyprDay2NoParam = !(builtins.elem \"ipv6.disable=1\" hyprIpv6Cfg.boot.kernelParams);\n"
        "  hyprDay2VmIpv6  = (!hyprIpv6Cfg.kikko.bricks.vmIsolatedHost.disableIpv6) && (!hyprIpv6Cfg.kikko.bricks.vmAppGuests.disableIpv6);\n"
        "  xfsEphAsserts   = checkAsserts xfsEphCfg;\n"
        "  xfsEphPersist   = xfsEphCfg.fileSystems.\"/persist\".device == \"/dev/vgkikko/root\";\n"
        "  xfsEphVmsBind   = xfsEphCfg.fileSystems.\"/var/lib/kikko-vms\".fsType == \"none\";\n"
        "  xfsEphNoVarLv   = !(xfsEphCfg.fileSystems ? \"/var\");\n"
        "  xfsEphDrv       = builtins.isString xfsEphCfg.system.build.toplevel.drvPath;\n"
        "  zfsEphAsserts   = checkAsserts zfsEphCfg;\n"
        "  zfsEphPersist   = zfsEphCfg.fileSystems.\"/persist\".device == \"rpool/root\" && builtins.elem \"zfsutil\" zfsEphCfg.fileSystems.\"/persist\".options;\n"
        "  zfsEphDrv       = builtins.isString zfsEphCfg.system.build.toplevel.drvPath;\n"
        "  etcOvAsserts    = checkAsserts etcOvCfg;\n"
        "  etcOvRo         = etcOvCfg.system.etc.overlay.enable && (!etcOvCfg.system.etc.overlay.mutable);\n"
        "  etcOvNixosBind  = etcOvCfg.fileSystems.\"/etc/nixos\".device == \"/var/lib/kikko-nixos\";\n"
        "  etcOvSshKey     = (builtins.head etcOvCfg.services.openssh.hostKeys).path == \"/var/lib/kikko-ssh/ssh_host_ed25519_key\";\n"
        "  etcOvDrv        = builtins.isString etcOvCfg.system.build.toplevel.drvPath;\n"
        "  ephEtcAsserts   = checkAsserts ephEtcCfg;\n"
        "  ephEtcRo        = ephEtcCfg.system.etc.overlay.enable && (!ephEtcCfg.system.etc.overlay.mutable);\n"
        "  ephEtcNixosBind = ephEtcCfg.fileSystems.\"/etc/nixos\".device == \"/persist/static/nixos\";\n"
        "  ephEtcSshKey    = (builtins.head ephEtcCfg.services.openssh.hostKeys).path == \"/persist/static/ssh/ssh_host_ed25519_key\";\n"
        "  ephEtcDrv       = builtins.isString ephEtcCfg.system.build.toplevel.drvPath;\n"
        "  pdeskAsserts    = checkAsserts pdeskCfg;\n"
        "  pdeskDm         = pdeskCfg.kikko.bricks.desktopHyprlandSeatd.displayManager == \"tuigreet\";\n"
        "  pdeskPolkitOff  = !pdeskCfg.security.polkit.enable;\n"
        "  pdeskDrv        = builtins.isString pdeskCfg.system.build.toplevel.drvPath;\n"
        "  bareAsserts     = checkAsserts bareCfg;\n"
        "  bareDrv         = builtins.isString bareCfg.system.build.toplevel.drvPath;\n"
        "  sysGuiDm        = sysGuiCfg.kikko.bricks.vmSysGui.displayManager == \"tuigreet\";\n"
        "}\n"))
    (def r (common/run-proc ["nix" "--extra-experimental-features" "nix-command flakes"
                             "eval" "--offline" "--impure" "--json" "--expr" expr]
                            :cwd repo-root))
    (when (not= (get r :exit-code) 0)
      (error (string "kikko-plan --eval-test real-Nixpkgs evaluation failed:\n" (get r :stderr))))
    (def res (json/decode (get r :stdout)))
    (each [k v] (pairs res)
      (when (not= v true)
        (error (string "kikko-plan --eval-test assertion '" k "' returned: " v)))))
  (print "[PASS] kikko-plan.janet --eval-test (12 real locked-Nixpkgs nixosSystem closures: tty-hardened detached-LUKS2, Day-2 IPv6 flip, personal-desktop, hyprland-vms P1/P2/IPv6, xfs-thin-lvm+ephemeral+VM, zfs+ephemeral, etc-overlay-audit standalone, ephemeral+etc-overlay composed, bare, sys-gui)."))

(defn main
  [& argv]
  (def args (array/slice argv 1))
  (def repo-root (try (common/find-repo-root) ([_] (os/cwd))))
  (var self-test? false)
  (var eval-test? false)
  (var non-interactive? false)
  (var skip-catalog? false)
  (var verify-dir nil)
  (var spec-path nil)
  (var out-dir nil)
  (var profile-arg nil)
  (def ack-args @[])
  (var i 0)
  (while (< i (length args))
    (case (get args i)
      "--self-test"       (set self-test? true)
      "--eval-test"       (set eval-test? true)
      "--non-interactive" (set non-interactive? true)
      "--skip-catalog"    (set skip-catalog? true)
      "--spec"            (do (++ i) (set spec-path (get args i)))
      "--out"             (do (++ i) (set out-dir (get args i)))
      "--profile"         (do (++ i) (set profile-arg (get args i)))
      "--ack-downgrade"   (do
                            (++ i)
                            (def ak (get args i))
                            (when (or (nil? ak) (= ak ""))
                              (error "--ack-downgrade requires <brick>:<key>=<val>"))
                            (array/push ack-args ak))
      "verify"            (do
                            (++ i)
                            (def vd (get args i))
                            (when (or (nil? vd) (= vd ""))
                              (error "verify requires a staging directory path: kikko-plan.janet verify <dir>"))
                            (set verify-dir vd))
      "plan"              nil
      "-h"                (do (print "Usage: kikko-plan.janet [plan|verify <dir>] [--profile <name>] [--out <dir>] [--ack-downgrade <brick>:<key>=<val>] [--skip-catalog] [--non-interactive --spec <plan.json>] [--self-test] [--eval-test]") (os/exit 0))
      "--help"            (do (print "Usage: kikko-plan.janet [plan|verify <dir>] [--profile <name>] [--out <dir>] [--ack-downgrade <brick>:<key>=<val>] [--skip-catalog] [--non-interactive --spec <plan.json>] [--self-test] [--eval-test]") (os/exit 0))
      (error (string "unknown kikko-plan flag: " (get args i))))
    (++ i))

  (policy/refuse-root! "kikko-plan")

  (when self-test?
    (run-self-test repo-root)
    (os/exit 0))

  (when eval-test?
    (run-eval-test repo-root)
    (os/exit 0))

  (when verify-dir
    (def vr (cmd-verify-staging verify-dir repo-root ack-args skip-catalog?))
    (def sc-note (if (get vr :shellcheck) "nix-parse/bash/shellcheck passed" "nix-parse/bash passed; shellcheck not on PATH"))
    (def lock-note (if (get vr :flakeLockChecked)
                     "flake.lock graph+pins verified"
                     "flake.lock absent (flake.nix pinned to exact commit revs)"))
    (def cat-note (if (get vr :catalogChecked)
                    (string "catalog brick digests + " lock-note " + securityPolicy verified")
                    "catalog/securityPolicy SKIPPED (--skip-catalog)"))
    (print (string "[PASS] kikko-plan verify: " (get vr :files) " staged file(s) clean (SHA256SUMS, " cat-note ", zero hidden dotfiles/symlinks, " sc-note ")."))
    (os/exit 0))

  (if non-interactive?
    (do
      (when (nil? spec-path) (error "--non-interactive requires --spec <plan.json>"))
      (when (nil? out-dir)   (error "--non-interactive requires --out <dir>"))
      (def raw-spec (json/decode (slurp spec-path)))
      (when (and profile-arg (not (present-key? raw-spec "profile")))
        (put raw-spec "profile" profile-arg))
      (def res (materialize-plan repo-root raw-spec out-dir ack-args))
      (print (json/encode {"ok" true "out" (get res :out) "emitted" (get res :emitted) "acceptedDowngrades" (get res :acceptedDowngrades)})))
    (run-interactive-tui repo-root out-dir profile-arg ack-args)))
