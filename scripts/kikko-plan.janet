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

(defn- lexical-abs-path
  "Resolve `path` lexically against `(os/cwd)` without following symlinks."
  [path]
  (def raw (if (string/has-prefix? "/" path) path (common/path-join (os/cwd) path)))
  (def stack @[])
  (each part (string/split "/" raw)
    (cond
      (or (= part "") (= part ".")) nil
      (= part "..") (when (> (length stack) 0) (array/pop stack))
      (array/push stack part)))
  (if (= (length stack) 0) "/" (string "/" (string/join stack "/"))))

(defn- reject-symlink-ancestors
  "Resolve `path` lexically to an absolute path and verify NO ancestor or target component is a symlink."
  [path]
  (def abs (lexical-abs-path path))
  (var cur "")
  (each part (string/split "/" abs)
    (when (> (length part) 0)
      (set cur (string cur "/" part))
      (when-let [st (os/lstat cur)]
        (when (= (get st :mode) :link)
          (error (string "refusing staging path containing symlink component: " cur))))))
  abs)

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
   {:description "Voidvault lane: hardened encrypted Linux TTY (Polkit-free, hidepid=2, PAM, encrypted DNS + nftables; zero GUI, zero inputs.kikko)."
    :bricks @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"]
    :containedApps @[]
    :defaultBootstrapMode "single-phase"}

   "hyprland-vms"
   {:description "Kikko Workstation lane: Polkit-free Hyprland + seatd + Wi-Fi (iwd) + full KVM/Wayland App VM isolation (vhost-user vsock, isolated waypipe/FIDO2, patch airlock)."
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
     "enableXwayland" true "blockVmLanEgress" true})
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
      "blockVmLanEgress" (get-bool "blockVmLanEgress" true)})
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
      (error "toggles.blockVmLanEgress requires brick 'vm-isolated-host'")))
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
  (w "## 6. Day-2 Feature Toggles & Store Verification")
  (w "```bash")
  (w "# Flip any Day-2 feature gate (e.g. disableIpv6, displayManager, sshAutoStart) in /etc/nixos/kikko-options.nix:")
  (w "sudo vim /etc/nixos/kikko-options.nix && sudo nixos-rebuild switch --flake /etc/nixos#" (get spec "hostName"))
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
  (def has-ephemeral (truthy? (some |(= $ "ephemeral-root") (get spec "bricks"))))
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
  (when has-ephemeral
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
  (def has-ipv6  (or has-net has-wifi has-ssh has-kern has-vm has-appvm))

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
      (a "        " uk " = [ " (nix-str user-name) " ];"))
    (case b
      "net-dnscrypt-nftables"
      (do
        (mark "disableIpv6" "blockDirectDns" "randomizeEtherMac")
        (a "        inherit disableIpv6 blockDirectDns;")
        (a "        randomizeEtherMac = randomizeMac;")
        (when has-ssh
          (mark "allowedTcpPorts")
          (a "        allowedTcpPorts = lib.optional sshOpenPort22 22;")))
      "wifi-iwd-impala"
      (do
        (mark "disableIpv6" "randomizeMac")
        (a "        inherit disableIpv6 randomizeMac;"))
      "ssh-sftp-airlock"
      (do
        (mark "disableIpv6" "autoStart")
        (a "        inherit disableIpv6;")
        (a "        autoStart = sshAutoStart;"))
      "kernel-hardened"
      (do
        (mark "disableIpv6")
        (a "        inherit disableIpv6;"))
      "desktop-hyprland-seatd"
      (do
        (mark "displayManager" "enableXwayland")
        (a "        inherit displayManager enableXwayland;"))
      "vm-sys-gui"
      (do
        (mark "displayManager")
        (a "        inherit displayManager;"))
      "vm-isolated-host"
      (do
        (mark "disableIpv6" "blockVmLanEgress")
        (a "        inherit disableIpv6 blockVmLanEgress;"))
      "vm-app-guests"
      (do
        (mark "disableIpv6")
        (a "        inherit disableIpv6;"))
      "ephemeral-root"
      (do
        (def pdev
          (cond
            (= fs "zfs") (string (or (get-in plan ["zfs" "poolName"]) "rpool") "/root")
            (truthy? (get-in plan ["lvm" "enable"])) (string "/dev/" (or (get-in plan ["lvm" "vgName"]) "vg0") "/root")
            (string "/dev/mapper/" (or (get-in plan ["luksRoot" "mapperName"]) "crypted-root"))))
        (mark "persistDevice")
        (a "        persistDevice = " (nix-str pdev) ";")
        (when (= fs "zfs")
          (mark "zfsPool")
          (a "        zfsPool = " (nix-str (or (get-in plan ["zfs" "poolName"]) "rpool")) ";"))))

    # Cross-brick & appliance overrides (sorted deterministically; skip keys already emitted above)
    (each [k v] (sort-by first (pairs ovs))
      (when (not (get written-keys k))
        (mark k)
        (a "        " k " = " (format-nix-val v) ";")))

    # Contained App VMs under vm-app-guests
    (when (and (= b "vm-app-guests") (> (length apps) 0))
      (a "        apps = {")
      (each aname apps
        (def ca (get-in catalog ["isolation" "containedApps" aname]))
        (def sdir (get ca "sharedDirDefault"))
        (def eff-sdir (if (and (string? sdir) (> (length sdir) 0))
                        (string/replace-all "<user>" user-name sdir)
                        nil))
        (def pkgs-list (map format-pkg-ref (get ca "packages")))
        (a "          " aname " = {")
        (a "            uid                 = " (format-nix-val (get ca "uid")) ";")
        (a "            cid                 = " (format-nix-val (get ca "cid")) ";")
        (a "            allowUnfree         = " (format-nix-val (get ca "allowUnfree")) ";")
        (a "            allowUnfreePackages = " (format-nix-val (get ca "allowUnfreePackages")) ";")
        (a "            offline             = " (format-nix-val (get ca "offline")) ";")
        (a "            ephemeral           = " (format-nix-val (get ca "ephemeral")) ";")
        (a "            clipboardMode       = " (format-nix-val (get ca "clipboardMode")) ";")
        (a "            audio               = " (format-nix-val (get ca "audio")) ";")
        (a "            fido2               = " (format-nix-val (get ca "fido2")) ";")
        (a "            urlBroker           = " (format-nix-val (get ca "urlBroker")) ";")
        (a "            memoryMiB           = " (format-nix-val (get ca "memoryMiB")) ";")
        (a "            vcpus               = " (format-nix-val (get ca "vcpus")) ";")
        (a "            diskSizeGiB         = " (format-nix-val (get ca "diskSizeGiB")) ";")
        (when eff-sdir
          (a "            sharedDir           = " (nix-str eff-sdir) ";")
          (a "            sharedDirReadOnly   = " (format-nix-val (get ca "sharedDirReadOnly")) ";"))
        (when-let [bc (get ca "borderColor")]
          (when (string? bc)
            (a "            borderColor         = " (nix-str bc) ";")))
        (a "            command             = " (nix-str (get ca "command")) ";")
        (a "            desktopName         = " (nix-str (get ca "desktopName")) ";")
        (a "            packages            = p: [ " (string/join pkgs-list " ") " ];")
        (a "          };"))
      (a "        };"))

    (when (> (length lines) 0)
      (array/push blocks [camel lines])))

  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# kikko-options.nix — Day-2 feature toggles & brick wiring (plain NixOS options)")
  (w "# Edit any toggle below and run: sudo nixos-rebuild switch --flake /etc/nixos#" (get spec "hostName"))
  (w "# Vendored `./bricks/*.nix` files stay byte-for-byte untouched for trivial upstream `diff -u`.")
  (if (= (length blocks) 0)
    (do
      (w "{ ... }:")
      (w "{")
      (w "  # No brick option overrides active (bare configuration).")
      (w "}"))
    (do
      (w "{ lib, options, ... }:")
      (w "let")
      (w "  # --- Day-2 Feature Toggles (plain Nix literals; zero Kikko runtime) ---")
      (when has-ipv6
        (w "  disableIpv6      = " (format-nix-val (get t "disableIpv6")) "; # Flip to false to enable IPv6 across kernel, firewall, Wi-Fi, SSH, and VMs"))
      (when has-net
        (w "  blockDirectDns   = " (format-nix-val (get t "blockDirectDns")) "; # Flip to false to allow direct port 53/853 bypassing dnscrypt-proxy"))
      (when (or has-net has-wifi)
        (w "  randomizeMac     = " (format-nix-val (get t "randomizeMac")) "; # Flip to false for static Ethernet/Wi-Fi MAC addresses"))
      (when has-ssh
        (w "  sshAutoStart     = " (format-nix-val (get t "sshAutoStart")) "; # Flip to true to start sshd at boot (add pubkey to users.users." user-name ".openssh.authorizedKeys.keys)")
        (when has-net
          (w "  sshOpenPort22    = " (format-nix-val (get t "sshOpenPort22")) "; # Flip to true alongside sshAutoStart to open TCP port 22 in nftables")))
      (when (or has-desk has-sysg)
        (w "  displayManager   = " (nix-str (get t "displayManager")) "; # \"none\" (TTY) | \"tuigreet\" | \"ly\" | \"agreety\""))
      (when has-desk
        (w "  enableXwayland   = " (format-nix-val (get t "enableXwayland")) "; # Flip to true only if a legacy X11 app needs XWayland on Host"))
      (when has-vm
        (w "  blockVmLanEgress = " (format-nix-val (get t "blockVmLanEgress")) "; # Flip to false to allow VM access to RFC1918 LAN"))
      (w "")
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
      (w "}")))
  (string buf))

(defn- render-flake-nix
  [spec catalog needs-kikko-input? phase1-bricks]
  (def host-name (get spec "hostName"))
  (def system    (get spec "system"))
  (def bricks    (get spec "bricks"))
  (def two-phase (= (get spec "bootstrapMode") "two-phase"))
  (def kikko-url (or (get spec "kikkoUrl") "github:vraelg/kikko"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# flake.nix — Generated by kikko-plan (Option B: self-owned NixOS flake)")
  (w "{")
  (w "  description = " (nix-str (string "Kikko planned NixOS host (" host-name ")")) ";")
  (w "")
  (w "  inputs = {")
  (w "    nixpkgs.url     = \"github:NixOS/nixpkgs/nixos-26.05\";")
  (w "    disko.url       = \"github:nix-community/disko\";")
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
  (def limine-sb     (and (= (get-in plan ["boot" "loader"]) "limine")
                          (truthy? (get-in plan ["boot" "limine" "secureBoot"]))))
  # Backing location on target filesystem mounted at /mnt during LiveUSB install:
  # - ephemeral-root: Disko mounts the persistent root backing volume at /mnt, which mounts at /persist on Boot #1 -> /mnt/static/nixos becomes /persist/static/nixos (bind-mounted to /etc/nixos).
  # - standard root: install directly into /mnt/etc/nixos.
  (def nixos-dst (if has-ephemeral "/mnt/static/nixos" "/mnt/etc/nixos"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "#!/usr/bin/env bash")
  (w "# run-install.sh — Stage-3 Dumb Executor generated by kikko-plan (READ BEFORE RUNNING)")
  (w "# Executes ONLY the explicit partitioning, NixOS install, and teardown steps below, then disappears.")
  (w "# Requires ZERO git on LiveUSB (invokes flakes strictly via path: references).")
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
  (w "")
  (w "teardown_storage() {")
  (each step (get rec "teardownSteps")
    (w "  " (string/replace-all "sudo " "" step) " || true"))
  (w "}")
  (w "")
  (w "on_exit() {")
  (w "  local rc=$?")
  (w "  [ -n \"${PW_TMP:-}\" ] && rm -f \"$PW_TMP\"")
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
      (w "  printf 'Type YES to wipe %s and install NixOS: ' \"$TARGET_DISK\"")
      (w "  read -r CONFIRM")
      (w "  [ \"$CONFIRM\" = \"YES\" ] || { echo \"Aborted.\" >&2; exit 1; }")
      (w "fi")))
  (w "")
  (w "cd \"$PLAN_DIR\"")
  (w "if [ ! -f \"$PLAN_DIR/flake.lock\" ]; then")
  (w "  nix --experimental-features \"nix-command flakes\" flake lock \"path:$PLAN_DIR\"")
  (w "fi")
  (w "")
  (w "# 1. Partition, encrypt, format, and mount target storage using locked .#disko")
  (w "nix --experimental-features \"nix-command flakes\" run \"path:$PLAN_DIR#disko\" -- --mode destroy,format,mount \"$PLAN_DIR/disko.nix\"")
  (w "INSTALL_MOUNTED=1")
  (w "")
  (w "# 2. Generate hardware-configuration.nix (modules/initrd only; Disko owns fileSystems)")
  (w "nixos-generate-config --no-filesystems --root /mnt")
  (w "install -o root -g root -m 0644 /mnt/etc/nixos/hardware-configuration.nix \"$PLAN_DIR/hardware-configuration.nix\"")
  (w "sed -i 's/includeHardwareConfig = false;/includeHardwareConfig = true;/' \"$PLAN_DIR/configuration.nix\"")
  (w "")
  (if needs-pw-file?
    (do
      (w "# 3. Provision declarative password hash file (double-entry confirmation; users.mutableUsers = false)")
      (w "PW_DEST=" (sh-sq pw-install-path))
      (w "PW_DIR=\"$(dirname \"$PW_DEST\")\"")
      (w "mkdir -p \"$PW_DIR\"")
      (w "chown root:root \"$PW_DIR\"")
      (w "chmod 0700 \"$PW_DIR\"")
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
  (w "# 4. Persist root-owned flat self-owned NixOS configuration + RECOVERY.md (zero TUI installed)")
  (w "DEST_NIXOS=" (sh-sq nixos-dst))
  (w "mkdir -p \"$DEST_NIXOS\"")
  (w "chown root:root \"$DEST_NIXOS\"")
  (w "chmod 0755 \"$DEST_NIXOS\"")
  (w "for f in flake.nix flake.lock disko.nix configuration.nix hardware-configuration.nix kikko-options.nix RECOVERY.md PLAN-SUMMARY.txt; do")
  (w "  [ -f \"$PLAN_DIR/$f\" ] && install -o root -g root -m 0644 \"$PLAN_DIR/$f\" \"$DEST_NIXOS/$f\"")
  (w "done")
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
  (w "")
  (w "# 5. Install NixOS closure cleanly")
  (w "nixos-install --no-root-passwd --flake \"path:$DEST_NIXOS#$TARGET_ATTR\"")
  (when (not needs-pw-file?)
    (w "echo \"Set password for user '$USER_NAME':\"")
    (w "nixos-enter --root /mnt -- passwd -- \"$USER_NAME\""))
  (when limine-sb
    (w "echo \"NOTE: Limine Secure Boot was enabled — boot into UEFI Setup Mode, run 'sudo sbctl create-keys && sudo sbctl enroll-keys && sudo nixos-rebuild boot', then enable Secure Boot in UEFI.\""))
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
  (w "echo \"Reboot into your hydrated system.\"")
  (string buf))

(defn- render-plan-summary
  [spec layout out-dir emitted-files needs-kikko-input?]
  (def plan (get layout "storagePlan"))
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
  (w "")
  (w "Emitted files (exact manifest):")
  (each f emitted-files (w "  - " f))
  (w "")
  (w "Stage-2 Human Inspection Gate (run BEFORE invoking sudo):")
  (w "  1. Automated check (zero dotfiles/symlinks, nix-parse, shellcheck): janet ./scripts/kikko-plan.janet verify " out-dir)
  (w "  2. Inspect every file on disk:  find " out-dir " -ls")
  (w "  3. Read dumb shell executor:    less " out-dir "/run-install.sh")
  (w "  4. Review Day-2 feature gates:  less " out-dir "/kikko-options.nix " out-dir "/disko.nix " out-dir "/configuration.nix")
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
   "run-install.sh" true
   "run-hydrate.sh" true})

(defn- cmd-verify-staging
  "Audit a Stage-1 staging directory: zero hidden dotfiles, zero symlinks, regular files only, strict file allowlist, nix-parse, bash -n, and shellcheck."
  [dir]
  (when (not (common/dir-exists? dir))
    (error (string "staging directory does not exist: " dir)))
  (reject-symlink-ancestors dir)
  (def sc-bin (common/which "shellcheck"))
  (def req-files @["flake.nix" "disko.nix" "configuration.nix" "kikko-options.nix" "RECOVERY.md" "run-install.sh" "PLAN-SUMMARY.txt"])
  (each rf req-files
    (def p (common/path-join dir rf))
    (def st (os/lstat p))
    (when (or (nil? st) (not= (get st :mode) :file))
      (error (string "staging directory missing required regular file: " rf))))
  (var count 0)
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
            (when (or (not= rel-prefix "bricks") (not (string/has-suffix? ".nix" entry)))
              (error (string "staging directory contains unexpected file under bricks/: " rel))))
          (++ count)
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
  {:ok true :files count :shellcheck (truthy? sc-bin)})

(defn- materialize-plan
  [repo-root raw-spec out-dir]
  (def host-name (opt-get raw-spec "hostName" "kikko"))
  (def user-name (opt-get raw-spec "user" "admin"))
  (def system    (opt-get raw-spec "system" "x86_64-linux"))
  (def time-zone (opt-get raw-spec "timeZone" "UTC"))
  (def locale    (opt-get raw-spec "locale" "en_US.UTF-8"))
  (def kikko-url (opt-get raw-spec "kikkoUrl" "github:vraelg/kikko"))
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

  (def needs-pw-file?  has-ephemeral)
  (def pw-runtime-path (string "/persist/static/passwords/" user-name))
  (def pw-install-path (string "/mnt/static/passwords/" user-name))

  # Determine standalone vendored bricks (copied verbatim!) vs flake-linked bricks (kernel / VM isolation).
  # Never vendor a brick whose path is also transitively imported by a selected flake-linked brick
  # (e.g. vm-app-guests imports ./vm-isolated-host.nix from the kikko flake store path), otherwise
  # NixOS sees two distinct paths for the same module and fails with duplicate option declarations.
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
  (write-out "kikko-options.nix" (render-kikko-options-nix spec cat plan seen cross-ovs))
  (each b vendored
    (def src (common/path-join repo-root (get-in cat ["bricks" b "file"])))
    (write-out (string "bricks/" b ".nix") (slurp src)))
  (write-out "RECOVERY.md" (render-recovery-md spec layout))
  (write-out "run-install.sh" (render-run-install-sh spec layout needs-pw-file? pw-install-path) true)
  (when (= boot-mode "two-phase")
    (write-out "run-hydrate.sh" (render-run-hydrate-sh spec) true))
  (def summary (render-plan-summary spec layout abs-out emitted needs-kikko-input?))
  (write-out "PLAN-SUMMARY.txt" summary)
  {:out abs-out :emitted emitted :summary summary :spec spec :layout layout})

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
  [repo-root out-dir init-profile]
  (print "=== Kikko Stage-1 Unprivileged TUI Planner (Option B — North Star) ===")
  (print "This planner writes ONLY to a private staging directory and NEVER touches any block device.")
  (when-let [lsblk (common/which "lsblk")]
    (def lr (common/run-proc [lsblk "-d" "-o" "NAME,SIZE,MODEL,TRAN"]))
    (when (= (get lr :exit-code) 0)
      (print "\nDetected disks (read-only lsblk):")
      (prin (get lr :stdout))))
  (print "")
  (print "Primary Lanes:")
  (print "  1) tty-hardened   — Voidvault lane: hardened Linux TTY + encrypted DNS/firewall (zero GUI, zero inputs.kikko)")
  (print "  2) hyprland-vms   — Kikko lane: Polkit-free Hyprland + seatd + full KVM/Wayland App VM isolation")
  (print "  3) specialized    — bare | server-airlock | laptop-minimal | hypervisor-minimal | app-hypervisor | studio-workstation | headless-sys-gui")
  (def lane-choice (or init-profile (prompt-str "Choose lane (1 | 2 | 3 or profile name)" "1")))
  (def profile
    (case lane-choice
      "1" "tty-hardened"
      "2" "hyprland-vms"
      "3" (prompt-str "Specialized profile (bare | server-airlock | laptop-minimal | hypervisor-minimal | app-hypervisor | studio-workstation | headless-sys-gui)" "server-airlock")
      lane-choice))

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
  (def loader    (prompt-str "Bootloader (limine | grub)" "limine"))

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
  (when (and (not= profile "bare")
             (= (string/ascii-lower (prompt-str "Include custom hardened Linux 6.18 kernel brick (requires build/cache)? (y/n)" "n")) "y"))
    (array/push extra-bricks "kernel-hardened"))

  # Day-2 toggle defaults (only prompt for toggles whose consumer brick is active; all editable later in /etc/nixos/kikko-options.nix)
  (def toggles @{})
  (when (not= profile "bare")
    (put toggles "disableIpv6"
         (not= (string/ascii-lower (prompt-str "Enable IPv6? (y/n — editable later in kikko-options.nix)" "n")) "y")))
  (when (or (= profile "hyprland-vms") (= profile "laptop-minimal") (= profile "hypervisor-minimal")
            (= profile "app-hypervisor") (= profile "studio-workstation"))
    (put toggles "displayManager" (prompt-str "Display manager (none [TTY] | tuigreet | ly | agreety)" "none")))
  (when (= profile "headless-sys-gui")
    (put toggles "displayManager" (prompt-str "sys-gui display manager (tuigreet | agreety | ly | none)" "tuigreet")))

  (def storage
    @{"targetDisk" disk
      "filesystem" fs
      "encryption" {"mode" enc "luksVersion" "luks2"}
      "boot"       {"loader" loader "layout" "split" "encryption" "none"}})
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
      "toggles" toggles})
  (when (= fs "zfs")
    (put raw-spec "zfsHostId" (random-zfs-host-id)))

  (def final-out (or out-dir (make-secure-staging-dir host-name)))
  (def res (materialize-plan repo-root raw-spec final-out))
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

(defn- run-self-test-verify-gates
  [d1]
  (def evil-dot (common/path-join d1 ".envrc"))
  (spit evil-dot "evil\n")
  (expect-err "staging-verify-hidden-dotfile" |(cmd-verify-staging d1))
  (os/rm evil-dot)
  (def evil-link (common/path-join d1 "sneaky.nix"))
  (os/symlink "/etc/hostname" evil-link)
  (expect-err "staging-verify-symlink" |(cmd-verify-staging d1))
  (os/rm evil-link)
  (def evil-extra (common/path-join d1 "untracked.nix"))
  (spit evil-extra "{}\n")
  (expect-err "staging-verify-untracked-file" |(cmd-verify-staging d1))
  (os/rm evil-extra)
  (when-let [mkfifo-bin (common/which "mkfifo")]
    (def evil-fifo (common/path-join d1 "evil.nix"))
    (common/run-proc [mkfifo-bin evil-fifo])
    (expect-err "staging-verify-fifo" |(cmd-verify-staging d1))
    (os/rm evil-fifo)))

(defn- run-self-test
  [repo-root]
  (def tmp-base (string "/tmp/kikko-plan-selftest-" (common/unique-tmp-tag)))
  (rm-rf tmp-base)
  (mkdir-p tmp-base)
  (defer (rm-rf tmp-base)
    # Test 1: Voidvault Lane (tty-hardened) + Detached LUKS2 + JSON null tolerance + ZERO kikko input + seeded flake.lock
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
    (when (or (string/find "git init" inst1) (string/find "git -c" inst1) (string/find "cp -a" inst1))
      (error "run-install.sh must not invoke git or UID-preserving cp -a"))
    (when (not (string/find "install -o root -g root -m 0644" inst1))
      (error "run-install.sh missing root-owned install -o root -g root"))
    (when (not (string/find "disableIpv6      = false;" opts1))
      (error "Day-2 toggle disableIpv6 = false missing in kikko-options.nix"))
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

    # Test 3 (C6): ephemeral-root on btrfs-luks2 + double-entry password confirmation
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

    (each d [d1 d2 d3 d4 d5]
      (cmd-verify-staging d))
    (run-self-test-verify-gates d1)
    (run-self-test-negatives repo-root tmp-base))
  (print "[PASS] kikko-plan.janet --self-test (tty-hardened detached-LUKS2 + hyprland-vms crossBrickRules/containedApps + Day-2 kikko-options.nix + ephemeral-root + GRUB LUKS1 + ZFS/bare + hardened verify gate passed)."))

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
  (print "[PASS] kikko-plan.janet --eval-test (9 real locked-Nixpkgs nixosSystem closures: tty-hardened detached-LUKS2, Day-2 IPv6 flip, hyprland-vms P1/P2/IPv6, xfs-thin-lvm+ephemeral+VM, zfs+ephemeral, bare, sys-gui)."))

(defn main
  [& argv]
  (def args (array/slice argv 1))
  (def repo-root (try (common/find-repo-root) ([_] (os/cwd))))
  (var self-test? false)
  (var eval-test? false)
  (var non-interactive? false)
  (var allow-root? false)
  (var verify-dir nil)
  (var spec-path nil)
  (var out-dir nil)
  (var profile-arg nil)
  (var i 0)
  (while (< i (length args))
    (case (get args i)
      "--self-test"       (set self-test? true)
      "--eval-test"       (set eval-test? true)
      "--non-interactive" (set non-interactive? true)
      "--allow-root"      (set allow-root? true)
      "--spec"            (do (++ i) (set spec-path (get args i)))
      "--out"             (do (++ i) (set out-dir (get args i)))
      "--profile"         (do (++ i) (set profile-arg (get args i)))
      "verify"            (do
                            (++ i)
                            (def vd (get args i))
                            (when (or (nil? vd) (= vd ""))
                              (error "verify requires a staging directory path: kikko-plan.janet verify <dir>"))
                            (set verify-dir vd))
      "plan"              nil
      "-h"                (do (print "Usage: kikko-plan.janet [plan|verify <dir>] [--profile <name>] [--out <dir>] [--non-interactive --spec <plan.json>] [--allow-root] [--self-test] [--eval-test]") (os/exit 0))
      "--help"            (do (print "Usage: kikko-plan.janet [plan|verify <dir>] [--profile <name>] [--out <dir>] [--non-interactive --spec <plan.json>] [--allow-root] [--self-test] [--eval-test]") (os/exit 0))
      (error (string "unknown kikko-plan flag: " (get args i))))
    (++ i))

  (when self-test?
    (run-self-test repo-root)
    (os/exit 0))

  (when eval-test?
    (run-eval-test repo-root)
    (os/exit 0))

  (when verify-dir
    (def vr (cmd-verify-staging verify-dir))
    (def sc-note (if (get vr :shellcheck) "nix-parse/bash/shellcheck passed" "nix-parse/bash passed; shellcheck not on PATH"))
    (print (string "[PASS] kikko-plan verify: " (get vr :files) " staged file(s) clean (zero hidden dotfiles, zero symlinks, regular files only, " sc-note ")."))
    (os/exit 0))

  (when (not allow-root?)
    (def idr (common/run-proc ["id" "-u"]))
    (when (= (string/trim (get idr :stdout)) "0")
      (error "kikko-plan refuses to run as root (Stage-1 planner is unprivileged; pass --allow-root only on a root-only LiveUSB)")))

  (if non-interactive?
    (do
      (when (nil? spec-path) (error "--non-interactive requires --spec <plan.json>"))
      (when (nil? out-dir)   (error "--non-interactive requires --out <dir>"))
      (def raw-spec (json/decode (slurp spec-path)))
      (when (and profile-arg (not (present-key? raw-spec "profile")))
        (put raw-spec "profile" profile-arg))
      (def res (materialize-plan repo-root raw-spec out-dir))
      (print (json/encode {"ok" true "out" (get res :out) "emitted" (get res :emitted)})))
    (run-interactive-tui repo-root out-dir profile-arg)))
