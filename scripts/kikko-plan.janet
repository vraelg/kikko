#!/usr/bin/env janet
# scripts/kikko-plan.janet
# =============================================================================
# Kikko Stage-1 Unprivileged Monolithic TUI / CLI Planner (Option B)
# =============================================================================
# Architectural contract ("Plan -> Inspect -> Dumb Execute -> Disappear"):
#   Stage 1 (this tool, unprivileged): reads `lib/storage.nix` + `lib/disko-builder.nix`
#     + `bricks/appliances.nix`, emits flat self-owned NixOS files (`flake.nix`,
#     `disko.nix`, `configuration.nix`, `kikko-bricks.nix`, vendored `./bricks/*.nix`,
#     `RECOVERY.md`, `PLAN-SUMMARY.txt`) plus a short, linear, readable `./run-install.sh`
#     (and optional `./run-hydrate.sh` in two-phase mode) into a staging dir.
#     NEVER opens `/dev/*`, NEVER runs `disko`/`cryptsetup`/`nixos-install`.
#   Stage 2 (human): audits `find <dir> -ls`, reads `run-install.sh` & `.nix`.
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

(defn- nix-eval-json
  [repo-root expr &opt argstrs]
  (def argv @["nix-instantiate" "--eval" "--strict" "--json"])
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
  [repo-root storage-spec zfs-host-id zram-swap]
  (def spec-json (json/encode storage-spec))
  (def expr
    (string "{ specJson, zfsHostId, zramSwap }: "
            "let lib = import ./tests/mini-lib.nix; "
            "b = import ./lib/disko-builder.nix { inherit lib; }; "
            "in b.mkDiskoLayout { storage = builtins.fromJSON specJson; "
            "inherit zfsHostId; zramSwap = zramSwap == \"true\"; }"))
  (nix-eval-json repo-root expr
                 [["specJson" spec-json]
                  ["zfsHostId" (or zfs-host-id "")]
                  ["zramSwap" (if zram-swap "true" "false")]]))

(def- hostname-peg (peg/compile '(* (+ (range "az") (range "09")) (any (+ (range "az") (range "09") "-")) -1)))
(def- username-peg (peg/compile '(* (+ (range "az") "_") (any (+ (range "az") (range "09") (set "_-"))) -1)))
(def- tz-peg       (peg/compile '(* (some (+ (range "az") (range "AZ") (range "09") (set "_+.-")))
                                    (any (* "/" (some (+ (range "az") (range "AZ") (range "09") (set "_+.-"))))) -1)))
(def- locale-peg   (peg/compile '(* (some (+ (range "az") (range "AZ") (range "09") (set "_@.-"))) -1)))
(def- url-peg      (peg/compile '(* (some (+ (range "az") (range "AZ") (range "09") (set "_.:/+-"))) -1)))
(def- hex8-peg     (peg/compile '(* (repeat 8 (+ (range "09") (range "af"))) -1)))

(def- reserved-zfs-host-ids {"8425e349" true "a1b2c3d4" true "00000000" true})

(defn- valid-hostname?
  [s]
  (and (string? s) (> (length s) 0) (<= (length s) 63)
       (not (string/has-suffix? "-" s))
       (not (nil? (peg/match hostname-peg s)))))

(defn- valid-username?
  [s]
  (and (string? s) (> (length s) 0) (<= (length s) 32)
       (not= s "root")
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

(defn- reject-symlink-ancestors
  [path]
  (var cur (if (string/has-prefix? "/" path) "" "."))
  (each part (string/split "/" path)
    (when (> (length part) 0)
      (set cur (if (= cur "") (string "/" part) (string cur "/" part)))
      (when-let [st (os/lstat cur)]
        (when (= (get st :mode) :link)
          (error (string "refusing staging path containing symlink component: " cur)))))))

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

(defn- render-recovery-md
  [spec layout]
  (def plan (get layout "storagePlan"))
  (def rec  (get layout "recovery"))
  (def buf  @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# Offline LiveUSB Recovery Guide (" (get spec "hostName") ")")
  (w "")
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
  (w "## 6. Post-Boot Store Verification (Stock Nix CLI)")
  (w "```bash")
  (w "# Verify active Nix closure contents against /nix/store hashes:")
  (w "sudo nix-store --verify --check-contents")
  (w "```")
  (string buf))

(defn- render-configuration-nix
  [spec plan needs-pw-file? pw-file-path]
  (def is-limine     (= (get-in plan ["boot" "loader"]) "limine"))
  (def limine-sb     (and is-limine (truthy? (get-in plan ["boot" "limine" "secureBoot"]))))
  (def limine-enroll (and is-limine (truthy? (get-in plan ["boot" "limine" "enrollConfig"]))))
  (def efi-mp        (or (get-in plan ["boot" "efiMountPoint"]) (if is-limine "/boot" "/boot/efi")))
  (def boot-enc      (get-in plan ["boot" "encryption"]))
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
      (w "    biosSupport             = lib.mkDefault false;")
      (w "    enableEditor            = lib.mkDefault false;")
      (w "    validateChecksums       = lib.mkDefault true;")
      (w "    panicOnChecksumMismatch = lib.mkDefault true;")
      (w "    enrollConfig            = lib.mkDefault " (if limine-enroll "true" "false") ";")
      (when limine-sb
        (w "    secureBoot.enable       = lib.mkDefault true;"))
      (w "    maxGenerations          = lib.mkDefault 10;")
      (w "  };"))
    (do
      (w "  boot.loader.grub = {")
      (w "    enable             = lib.mkDefault true;")
      (w "    efiSupport         = lib.mkDefault true;")
      (w "    device             = lib.mkDefault \"nodev\";")
      (when has-grub-luks
        (w "    enableCryptodisk   = lib.mkDefault true;"))
      (w "    configurationLimit = lib.mkDefault 10;")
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

(defn- render-kikko-bricks-nix
  [spec catalog plan]
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# kikko-bricks.nix — Brick wiring generated by kikko-plan (plain NixOS options)")
  (w "{ ... }:")
  (w "{")
  (def user-name (get spec "user"))
  (def sel (get spec "bricks"))
  (def fs (get plan "filesystem"))
  (def lvm-en (truthy? (get-in plan ["lvm" "enable"])))
  (each b sel
    (def bmeta (get-in catalog ["bricks" b]))
    (def root  (get bmeta "optionRoot"))
    (def uk    (get bmeta "userKnob"))
    (when (and root uk (not= uk :null))
      (w "  " root "." uk " = [ " (nix-str user-name) " ];"))
    (when (= b "kernel-hardened")
      (w "  " root ".filesystem = " (nix-str fs) ";")
      (w "  " root ".enableLvm = " (if lvm-en "true" "false") ";"))
    (when (= b "ephemeral-root")
      (w "  " root ".layout = " (nix-str fs) ";")
      (when (= fs "zfs")
        (w "  " root ".zfsPool = " (nix-str (or (get-in plan ["zfs" "poolName"]) "rpool")) ";"))))
  (w "}")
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
    (w "    kikko.inputs.nixpkgs.follows = \"nixpkgs\";"))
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
  (w "          ./kikko-bricks.nix")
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
  (w "if [ ! -d .git ]; then")
  (w "  git -c safe.directory=\"$PLAN_DIR\" init -q && git -c safe.directory=\"$PLAN_DIR\" add -A")
  (w "fi")
  (w "if [ ! -f flake.lock ]; then")
  (w "  nix --experimental-features \"nix-command flakes\" flake lock")
  (w "  git -c safe.directory=\"$PLAN_DIR\" add flake.lock")
  (w "fi")
  (w "")
  (w "# 1. Partition, encrypt, format, and mount target storage using locked .#disko")
  (w "nix --experimental-features \"nix-command flakes\" run .#disko -- --mode destroy,format,mount ./disko.nix")
  (w "")
  (w "# 2. Generate hardware-configuration.nix (modules/initrd only; Disko owns fileSystems)")
  (w "nixos-generate-config --no-filesystems --root /mnt")
  (w "cp /mnt/etc/nixos/hardware-configuration.nix \"$PLAN_DIR/hardware-configuration.nix\"")
  (w "sed -i 's/includeHardwareConfig = false;/includeHardwareConfig = true;/' \"$PLAN_DIR/configuration.nix\"")
  (w "git -c safe.directory=\"$PLAN_DIR\" add -A")
  (w "")
  (if needs-pw-file?
    (do
      (w "# 3. Provision declarative password hash file (required when users.mutableUsers = false)")
      (w "PW_DEST=" (sh-sq pw-install-path))
      (w "PW_DIR=\"$(dirname \"$PW_DEST\")\"")
      (w "mkdir -p \"$PW_DIR\"")
      (w "chmod 0700 \"$PW_DIR\"")
      (w "if [ ! -s \"$PW_DEST\" ]; then")
      (w "  echo \"Enter login password for user '$USER_NAME' (stored as salted hash at $PW_DEST):\"")
      (w "  PW_TMP=\"$(mktemp \"$PW_DIR/.pw.XXXXXX\")\"")
      (w "  chmod 0400 \"$PW_TMP\"")
      (w "  trap 'rm -f \"$PW_TMP\"' EXIT")
      (w "  if command -v mkpasswd >/dev/null 2>&1; then")
      (w "    mkpasswd -m yescrypt > \"$PW_TMP\"")
      (w "  else")
      (w "    openssl passwd -6 > \"$PW_TMP\"")
      (w "  fi")
      (w "  [ -s \"$PW_TMP\" ] || { echo \"ERROR: empty password hash\" >&2; exit 1; }")
      (w "  mv -f \"$PW_TMP\" \"$PW_DEST\"")
      (w "  trap - EXIT")
      (w "fi"))
    (do
      (w "# 3. Mutable users enabled; user password will be set via nixos-enter after nixos-install.")))
  (w "")
  (w "# 4. Persist flat self-owned NixOS configuration + RECOVERY.md (zero TUI installed)")
  (w "DEST_NIXOS=" (sh-sq nixos-dst))
  (w "mkdir -p \"$DEST_NIXOS\"")
  (w "for f in flake.nix flake.lock disko.nix configuration.nix hardware-configuration.nix kikko-bricks.nix RECOVERY.md PLAN-SUMMARY.txt; do")
  (w "  [ -f \"$PLAN_DIR/$f\" ] && cp -a \"$PLAN_DIR/$f\" \"$DEST_NIXOS/\"")
  (w "done")
  (w "[ -d \"$PLAN_DIR/bricks\" ] && cp -a \"$PLAN_DIR/bricks\" \"$DEST_NIXOS/\"")
  (when two-phase
    (w "[ -f \"$PLAN_DIR/run-hydrate.sh\" ] && cp -a \"$PLAN_DIR/run-hydrate.sh\" \"$DEST_NIXOS/\""))
  (w "")
  (w "# 5. Install NixOS closure cleanly")
  (w "nixos-install --no-root-passwd --flake \"$DEST_NIXOS#$TARGET_ATTR\"")
  (when (not needs-pw-file?)
    (w "echo \"Set password for user '$USER_NAME':\"")
    (w "nixos-enter --root /mnt -- passwd -- \"$USER_NAME\""))
  (when limine-sb
    (w "echo \"NOTE: Limine Secure Boot was enabled — boot into UEFI Setup Mode, run 'sudo sbctl create-keys && sudo sbctl enroll-keys && sudo nixos-rebuild boot', then enable Secure Boot in UEFI.\""))
  (w "")
  (w "# 6. Clean unmount & storage teardown")
  (each step (get rec "teardownSteps")
    (w (string/replace "sudo " "" step)))
  (w "echo \"Install complete. Remove LiveUSB and reboot.\"")
  (when two-phase
    (w "echo \"After booting NVMe, run 'sudo /etc/nixos/run-hydrate.sh' once to complete Phase-2 hydration.\""))
  (string buf))

(defn- render-run-hydrate-sh
  [spec]
  (def host-name (get spec "hostName"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "#!/usr/bin/env bash")
  (w "# run-hydrate.sh — Stage-3 Phase-2 NVMe Hydration Executor generated by kikko-plan")
  (w "# Builds full custom kernel / VM Guest images on NVMe with rescue GC root, switches, and removes itself.")
  (w "set -euo pipefail")
  (w "")
  (w "HOST=" (sh-sq host-name))
  (w "if [ \"$(id -u)\" -ne 0 ]; then")
  (w "  echo \"ERROR: run-hydrate.sh must be executed as root (sudo $0)\" >&2")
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
  (w "echo \"==> Building and activating full configuration /etc/nixos#$HOST\"")
  (w "nixos-rebuild boot --flake \"/etc/nixos#$HOST\"")
  (w "echo \"==> Phase-2 hydration built cleanly and installed as next boot default.\"")
  (w "echo \"==> Removing one-shot /etc/nixos/run-hydrate.sh so zero installer scripts remain.\"")
  (w "rm -f /etc/nixos/run-hydrate.sh")
  (w "echo \"Reboot into your hydrated system.\"")
  (string buf))

(defn- render-plan-summary
  [spec layout out-dir emitted-files]
  (def plan (get layout "storagePlan"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "=== KIKKO STAGE-1 PLAN SUMMARY (UNPRIVILEGED — ZERO DISK WRITES PERFORMED) ===")
  (w "Staging dir:    " out-dir)
  (w "Host / System:  " (get spec "hostName") " (" (get spec "system") "), user=" (get spec "user"))
  (w "Storage:        " (get plan "filesystem")
     (if (get-in plan ["lvm" "enable"]) (if (get-in plan ["lvm" "thinPool"]) "+thin-lvm" "+lvm") "")
     " enc=" (get-in plan ["encryption" "mode"])
     (if (truthy? (get plan "detachedHeader")) "+detached-header" "")
     " boot=" (get-in plan ["boot" "loader"]) "-" (get-in plan ["boot" "layout"])
     " disk=" (get plan "targetDisk")
     (if (truthy? (get plan "usesSeparateBootDisk")) (string " bootDisk=" (get plan "bootDisk")) ""))
  (w "Bootstrap mode: " (get spec "bootstrapMode"))
  (w "Bricks:         " (if (> (length (get spec "bricks")) 0) (string/join (get spec "bricks") ", ") "none"))
  (w "")
  (w "Emitted files (exact manifest):")
  (each f emitted-files (w "  - " f))
  (w "")
  (w "Stage-2 Human Inspection Gate (run BEFORE invoking sudo):")
  (w "  1. Check for ANY hidden or unexpected files:  find " out-dir " -ls")
  (w "  2. Audit the dumb shell executor line-by-line: less " out-dir "/run-install.sh")
  (w "  3. Inspect disko.nix & configuration.nix:      less " out-dir "/disko.nix " out-dir "/configuration.nix")
  (w "Stage-3 Execution (runs once and disappears from target disk):")
  (w "  sudo " out-dir "/run-install.sh")
  (string buf))

(defn- materialize-plan
  [repo-root raw-spec out-dir]
  (def host-name (or (get raw-spec "hostName") "kikko"))
  (def user-name (or (get raw-spec "user") "admin"))
  (def system    (or (get raw-spec "system") "x86_64-linux"))
  (def time-zone (or (get raw-spec "timeZone") "UTC"))
  (def locale    (or (get raw-spec "locale") "en_US.UTF-8"))
  (def kikko-url (or (get raw-spec "kikkoUrl") "github:vraelg/kikko"))
  (def zfs-hid   (get raw-spec "zfsHostId"))
  (when (not (valid-hostname? host-name)) (error (string "invalid hostName (RFC 1123 lowercase [a-z0-9-]): " host-name)))
  (when (not (valid-username? user-name)) (error (string "invalid user (lowercase POSIX [a-z_][a-z0-9_-]*, non-root): " user-name)))
  (when (not (valid-system? system))      (error (string "invalid system (expected x86_64-linux or aarch64-linux): " system)))
  (when (not (valid-timezone? time-zone)) (error (string "invalid timeZone: " time-zone)))
  (when (not (valid-locale? locale))      (error (string "invalid locale: " locale)))
  (when (not (valid-kikko-url? kikko-url)) (error (string "invalid kikkoUrl: " kikko-url)))
  (when (and zfs-hid (not= zfs-hid "") (not (valid-zfs-host-id? zfs-hid)))
    (error (string "invalid zfsHostId (expected unique 8 lowercase hex chars, not 8425e349/a1b2c3d4/00000000): " zfs-hid)))
  (def boot-mode (or (get raw-spec "bootstrapMode") "single-phase"))
  (when (not (or (= boot-mode "single-phase") (= boot-mode "two-phase")))
    (error (string "invalid bootstrapMode (expected single-phase or two-phase): " boot-mode)))

  (reject-symlink-ancestors out-dir)

  (def cat (load-catalog repo-root))
  (def bricks (or (get raw-spec "bricks")
                  @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"]))
  (each b bricks
    (when (nil? (get-in cat ["bricks" b]))
      (error (string "unknown brick in plan: " b))))

  (def storage-spec (or (get raw-spec "storage")
                        {"targetDisk" "/dev/nvme0n1"
                         "filesystem" "btrfs"
                         "encryption" {"mode" "luks" "luksVersion" "luks2"}
                         "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}))
  (def zram-swap (if (has-key? raw-spec "zramSwap") (truthy? (get raw-spec "zramSwap")) true))
  (def layout (compile-disko-layout repo-root storage-spec zfs-hid zram-swap))
  (def plan (get layout "storagePlan"))

  (def has-ephemeral (truthy? (some |(= $ "ephemeral-root") bricks)))
  (when has-ephemeral
    (def fs (get plan "filesystem"))
    (def lvm-en (truthy? (get-in plan ["lvm" "enable"])))
    (def has-luks (truthy? (get-in plan ["encryption" "hasLuks"])))
    (when (= fs "bcachefs")
      (error "ephemeral-root auto layout does not support bcachefs; configure ephemeralRoot.layout = \"custom\" manually"))
    (when (and (= fs "xfs") (not lvm-en))
      (error "ephemeral-root with xfs requires LVM enabled (so /dev/vg0/root backs /persist)"))
    (when (and (= fs "ext4") lvm-en)
      (error "ephemeral-root with ext4 expects direct LUKS (non-LVM)"))
    (when (and (or (= fs "btrfs") (= fs "ext4")) (not has-luks))
      (error (string "ephemeral-root auto layout on " fs " expects LUKS encryption (/dev/mapper/crypted-root)"))))

  (def spec
    @{"hostName"      host-name
      "user"          user-name
      "timeZone"      time-zone
      "locale"        locale
      "system"        system
      "bootstrapMode" boot-mode
      "kikkoUrl"      kikko-url
      "bricks"        bricks})

  (def needs-pw-file?  has-ephemeral)
  (def pw-runtime-path (string "/persist/static/passwords/" user-name))
  (def pw-install-path (string "/mnt/static/passwords/" user-name))

  # Determine standalone vendored bricks vs flake-linked bricks (kernel / VM isolation).
  (var needs-kikko-input? false)
  (def vendored @[])
  (each b bricks
    (def bmeta (get-in cat ["bricks" b]))
    (if (truthy? (get bmeta "standaloneCopy"))
      (array/push vendored b)
      (set needs-kikko-input? true)))

  # Lean Phase-1 excludes heavy build-or-VM bricks (deferred to NVMe run-hydrate.sh).
  (def phase1-bricks
    (filter (fn [b]
              (def bmeta (get-in cat ["bricks" b]))
              (and (= (get bmeta "realm") "foundation")
                   (not (truthy? (get bmeta "requiresBuildOrCache")))))
            bricks))

  (mkdir-p out-dir)
  (def emitted @[])
  (defn write-out [rel content &opt exec?]
    (def abs (common/path-join out-dir rel))
    (mkdir-p (common/parent-dir abs))
    (spit abs content)
    (when exec? (os/chmod abs 8r755))
    (array/push emitted rel))

  (write-out "flake.nix" (render-flake-nix spec cat needs-kikko-input? phase1-bricks))
  (write-out "disko.nix" (get layout "standaloneDiskoNix"))
  (write-out "configuration.nix" (render-configuration-nix spec plan needs-pw-file? pw-runtime-path))
  (write-out "kikko-bricks.nix" (render-kikko-bricks-nix spec cat plan))
  (each b vendored
    (def src (common/path-join repo-root (get-in cat ["bricks" b "file"])))
    (write-out (string "bricks/" b ".nix") (slurp src)))
  (write-out "RECOVERY.md" (render-recovery-md spec layout))
  (write-out "run-install.sh" (render-run-install-sh spec layout needs-pw-file? pw-install-path) true)
  (when (= boot-mode "two-phase")
    (write-out "run-hydrate.sh" (render-run-hydrate-sh spec) true))
  (def summary (render-plan-summary spec layout out-dir emitted))
  (write-out "PLAN-SUMMARY.txt" summary)
  {:out out-dir :emitted emitted :summary summary :spec spec :layout layout})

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
  [repo-root out-dir]
  (print "=== Kikko Stage-1 Unprivileged TUI Planner (Option B) ===")
  (print "This planner writes ONLY to a staging directory and NEVER touches any block device.")
  (when-let [lsblk (common/which "lsblk")]
    (def lr (common/run-proc [lsblk "-d" "-o" "NAME,SIZE,MODEL,TRAN"]))
    (when (= (get lr :exit-code) 0)
      (print "\nDetected disks (read-only lsblk):")
      (prin (get lr :stdout))))
  (print "")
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
  (def bmode     (prompt-str "Bootstrap mode (single-phase | two-phase)" "single-phase"))
  (def add-desk  (= (string/ascii-lower (prompt-str "Include Hyprland + seatd + Wi-Fi (iwd)? (y/n)" "n")) "y"))
  (def add-vm    (= (string/ascii-lower (prompt-str "Include isolated App VM hypervisor bricks? (y/n)" "n")) "y"))

  (def bricks @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"])
  (when add-desk
    (array/push bricks "wifi-iwd-impala")
    (array/push bricks "desktop-hyprland-seatd"))
  (when add-vm
    (array/push bricks "vm-isolated-host")
    (array/push bricks "vm-gui-wayland")
    (array/push bricks "vm-patch-airlock")
    (array/push bricks "vm-app-guests"))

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
    @{"hostName" host-name "user" user-name "system" system
      "bootstrapMode" bmode "storage" storage "bricks" bricks})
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

(defn- run-self-test
  [repo-root]
  (def tmp-base (string "/tmp/kikko-plan-selftest-" (os/time)))
  (rm-rf tmp-base)
  (mkdir-p tmp-base)
  (defer (rm-rf tmp-base)
    # Test 1: Detached LUKS2 header on separate bootDisk (btrfs + Limine + two-phase hydrate)
    (def d1 (common/path-join tmp-base "detached-plan"))
    (materialize-plan repo-root
                      {"hostName" "detbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "bootstrapMode" "two-phase"
                       "storage" {"targetDisk" "/dev/disk/by-id/nvme-TestRoot"
                                  "bootDisk" "/dev/disk/by-id/usb-BootKey"
                                  "detachedHeader" true
                                  "filesystem" "btrfs"
                                  "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                  "luksRoot" {"payloadOffset" 0}
                                  "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}
                       "bricks" @["polkit-ban" "mounts-softpanorama" "pam-hardening" "kernel-hardened"]}
                      d1)
    (def inst1  (slurp (common/path-join d1 "run-install.sh")))
    (def disko1 (slurp (common/path-join d1 "disko.nix")))
    (def rec1   (slurp (common/path-join d1 "RECOVERY.md")))
    (when (not (string/find "BOOT_DISK='/dev/disk/by-id/usb-BootKey'" inst1))
      (error "detached-header run-install.sh missing BOOT_DISK wipe confirmation"))
    (when (not (string/find "git -c safe.directory=" inst1))
      (error "H6 regression: run-install.sh missing git -c safe.directory"))
    (when (not (string/find "lib.mkForce \"/kikko-root-luks.hdr:/dev/disk/by-partlabel/disk-boot-esp\"" disko1))
      (error "detached-header disko.nix missing Stage-1 crypttab header override"))
    (when (not (string/find "--header /tmp/kikko-hdr/kikko-root-luks.hdr" rec1))
      (error "detached-header RECOVERY.md missing --header unlock command"))
    (when (not (common/file-exists? (common/path-join d1 "run-hydrate.sh")))
      (error "two-phase plan missing run-hydrate.sh"))

    # Test 2: Custom-sized xfs-thin-lvm-luks2 + single-phase + zero hidden dotfiles
    (def d2 (common/path-join tmp-base "xfs-thin-plan"))
    (materialize-plan repo-root
                      {"hostName" "xfsbox"
                       "user" "admin"
                       "system" "aarch64-linux"
                       "bootstrapMode" "single-phase"
                       "storage" {"targetDisk" "/dev/vda"
                                  "filesystem" "xfs"
                                  "lvm" {"enable" true "thinPool" true
                                         "volumes" {"root" {"size" "50G"} "home" {"size" "300G"}}}
                                  "encryption" {"mode" "luks" "luksVersion" "luks2"}
                                  "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}
                       "bricks" @["polkit-ban" "mounts-softpanorama" "pam-hardening" "net-dnscrypt-nftables"]}
                      d2)
    (when (common/file-exists? (common/path-join d2 "run-hydrate.sh"))
      (error "single-phase plan unexpectedly emitted run-hydrate.sh"))
    (def disko2 (slurp (common/path-join d2 "disko.nix")))
    (when (or (not (string/find "\"50G\"" disko2)) (not (string/find "\"300G\"" disko2)))
      (error "custom xfs-thin-lvm LV sizes (50G/300G) missing in emitted disko.nix"))

    # Test 3 (C6): ephemeral-root on btrfs-luks2 MUST write /mnt/static/passwords & /mnt/static/nixos (NOT /mnt/persist/static)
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
    (def inst3 (slurp (common/path-join d3 "run-install.sh")))
    (def cfg3  (slurp (common/path-join d3 "configuration.nix")))
    (when (not (string/find "PW_DEST='/mnt/static/passwords/ops'" inst3))
      (error "C6 regression: ephemeral-root PW_DEST must be /mnt/static/passwords/ops"))
    (when (not (string/find "DEST_NIXOS='/mnt/static/nixos'" inst3))
      (error "C6 regression: ephemeral-root DEST_NIXOS must be /mnt/static/nixos"))
    (when (string/find "/mnt/persist/static" inst3)
      (error "C6 regression: double /persist path /mnt/persist/static found in run-install.sh"))
    (when (not (string/find "openssl passwd -6" inst3))
      (error "H6 regression: run-install.sh missing openssl passwd -6 fallback"))
    (when (not (string/find "hashedPasswordFile    = \"/persist/static/passwords/ops\";" cfg3))
      (error "C6 regression: configuration.nix must read /persist/static/passwords/ops at runtime"))

    # Test 4: GRUB unified LUKS1 (Voidvault classic single-prompt) sets efiSysMountPoint = /boot/efi & enableCryptodisk = true
    (def d4 (common/path-join tmp-base "grub-unified-plan"))
    (materialize-plan repo-root
                      {"hostName" "grubbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "bootstrapMode" "single-phase"
                       "storage" {"targetDisk" "/dev/vda"
                                  "filesystem" "ext4"
                                  "encryption" {"mode" "luks" "luksVersion" "luks1"}
                                  "boot" {"loader" "grub" "layout" "unified" "encryption" "grub-luks1"}}
                       "bricks" @["polkit-ban" "mounts-softpanorama"]}
                      d4)
    (def cfg4  (slurp (common/path-join d4 "configuration.nix")))
    (def inst4 (slurp (common/path-join d4 "run-install.sh")))
    (when (not (string/find "boot.loader.efi.efiSysMountPoint     = lib.mkDefault \"/boot/efi\";" cfg4))
      (error "GRUB unified layout missing efiSysMountPoint = /boot/efi"))
    (when (not (string/find "enableCryptodisk   = lib.mkDefault true;" cfg4))
      (error "GRUB unified LUKS1 missing enableCryptodisk = true"))
    (when (not (string/find "nixos-enter --root /mnt -- passwd -- \"$USER_NAME\"" inst4))
      (error "H6 regression: mutable user passwd missing -- separator"))

    # Test 5: ZFS native with unique non-reserved zfsHostId + random generator check
    (def rand-hid (random-zfs-host-id))
    (when (not (valid-zfs-host-id? rand-hid))
      (error (string "random-zfs-host-id returned invalid id: " rand-hid)))
    (def d5 (common/path-join tmp-base "zfs-plan"))
    (materialize-plan repo-root
                      {"hostName" "zfsbox"
                       "user" "ops"
                       "system" "x86_64-linux"
                       "bootstrapMode" "single-phase"
                       "zfsHostId" "5e71c0de"
                       "storage" {"targetDisk" "/dev/vda"
                                  "filesystem" "zfs"
                                  "encryption" {"mode" "native"}
                                  "boot" {"loader" "limine" "layout" "split" "encryption" "none"}}
                       "bricks" @["polkit-ban" "mounts-softpanorama"]}
                      d5)
    (def disko5 (slurp (common/path-join d5 "disko.nix")))
    (when (not (string/find "zfsHostId = \"5e71c0de\";" disko5))
      (error "ZFS disko.nix missing zfsHostId in config.h"))

    # Negative security/validation tests
    (when (not= (nix-str "a${b}c") "\"a\\${b}c\"")
      (error "C5 regression: nix-str failed to escape ${ interpolation"))
    (expect-err "bad-hostname-upper"
      |(materialize-plan repo-root {"hostName" "BadHost" "user" "ops"} (common/path-join tmp-base "neg1")))
    (expect-err "bad-user-root"
      |(materialize-plan repo-root {"hostName" "good" "user" "root"} (common/path-join tmp-base "neg2")))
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

    # Validate EVERY emitted .nix parses cleanly, EVERY .sh passes bash -n + shellcheck, and ZERO hidden dotfiles exist.
    (def sc-bin (common/which "shellcheck"))
    (each d [d1 d2 d3 d4 d5]
      (each rel (common/walk-files d (fn [_ _] true))
        (each seg (string/split "/" rel)
          (when (string/has-prefix? "." seg)
            (error (string "kikko-plan emitted hidden dotfile: " rel))))
        (def abs (common/path-join d rel))
        (when (string/has-suffix? ".nix" rel)
          (def pr (common/run-proc ["nix-instantiate" "--parse" abs]))
          (when (not= (get pr :exit-code) 0)
            (error (string "nix-instantiate --parse failed on " rel ": " (get pr :stderr)))))
        (when (string/has-suffix? ".sh" rel)
          (def br (common/run-proc ["bash" "-n" abs]))
          (when (not= (get br :exit-code) 0)
            (error (string "bash -n failed on " rel ": " (get br :stderr))))
          (when sc-bin
            (def sr (common/run-proc [sc-bin "-s" "bash" "-S" "warning" abs]))
            (when (not= (get sr :exit-code) 0)
              (error (string "shellcheck failed on " rel ":\n" (get sr :stdout) (get sr :stderr)))))))))
  (print "[PASS] kikko-plan.janet --self-test (detached LUKS2 header + xfs-thin-lvm + ephemeral-root C6 + GRUB unified LUKS1 + ZFS hostId + negative checks + nix-parse/bash/shellcheck passed)."))

(defn main
  [& argv]
  (def args (array/slice argv 1))
  (def repo-root (try (common/find-repo-root) ([_] (os/cwd))))
  (var self-test? false)
  (var non-interactive? false)
  (var allow-root? false)
  (var spec-path nil)
  (var out-dir nil)
  (var i 0)
  (while (< i (length args))
    (case (get args i)
      "--self-test"       (set self-test? true)
      "--non-interactive" (set non-interactive? true)
      "--allow-root"      (set allow-root? true)
      "--spec"            (do (++ i) (set spec-path (get args i)))
      "--out"             (do (++ i) (set out-dir (get args i)))
      "plan"              nil
      "-h"                (do (print "Usage: kikko-plan.janet [--out <dir>] [--non-interactive --spec <plan.json>] [--allow-root] [--self-test]") (os/exit 0))
      "--help"            (do (print "Usage: kikko-plan.janet [--out <dir>] [--non-interactive --spec <plan.json>] [--allow-root] [--self-test]") (os/exit 0))
      (error (string "unknown kikko-plan flag: " (get args i))))
    (++ i))

  (when self-test?
    (run-self-test repo-root)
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
      (def res (materialize-plan repo-root raw-spec out-dir))
      (print (json/encode {"ok" true "out" (get res :out) "emitted" (get res :emitted)})))
    (run-interactive-tui repo-root out-dir)))
