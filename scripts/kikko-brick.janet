#!/usr/bin/env janet
# scripts/kikko-brick.janet
# Minimal, zero-dependency reference pick-n-pull brick vendor, `# --- config.h ---`
# single-line patcher, fail-closed `bodySha256` + literal verifier, and
# `PROVENANCE.json` / `RECOVERY.md` emitter for Kikko's two-realm brickCatalog.
#
# Executable specification for the future KikkoScript (`kk`) bootstrapper:
# zero daemon, zero template engine, plain self-owned NixOS files on disk.

(import ./lib/common)
(import ./lib/json)

(def- config-sentinel "# --- config.h (redacted) ---")
(def- sig-namespace   "kikko-provenance-v1")

(def- linked-opt-line-peg
  (peg/compile
    ~{:ws (any (set " \t"))
      :seg (* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") (set "_-"))))
      :path (* :seg (some (* "." :seg)))
      :esc (* "\\" (set "\"\\ntr"))
      :schar (+ :esc (* (not (set "\"\\\n\r")) (not "${") 1))
      :str (* "\"" (any :schar) "\"")
      :int (* (? "-") (some (range "09")))
      :kw (+ (* "true" (not (range "az" "AZ" "09" "__")))
             (* "false" (not (range "az" "AZ" "09" "__")))
             (* "null" (not (range "az" "AZ" "09" "__"))))
      :scalar (+ :str :kw :int)
      :list (* "[" :ws (? (* :scalar (any (* (some (set " \t")) :scalar)))) :ws "]")
      :lit (+ :list :scalar)
      :main (* :ws ':path :ws "=" :ws ':lit ";" :ws (? (* "#" (any 1))) -1)}))

(def- start-marker-peg (peg/compile ~(* (any (set " \t")) "# --- config.h ---" (any (set " \t")) -1)))
(def- end-marker-peg   (peg/compile ~(* (any (set " \t")) "# --- /config.h ---" (any (set " \t")) -1)))
(def- blank-or-cmt-peg (peg/compile ~(* (any (set " \t")) (? (* "#" (any 1))) -1)))
(def- defaults-open-peg  (peg/compile ~(* (any (set " \t")) "defaults" (some (set " \t")) "=" (some (set " \t")) "{" (any (set " \t")) (? (* "#" (any 1))) -1)))
(def- defaults-close-peg (peg/compile ~(* (any (set " \t")) "};" (any (set " \t")) (? (* "#" (any 1))) -1)))

(def- nix-lit-peg
  (peg/compile
    ~{:ws (any (set " \t"))
      :ws1 (some (set " \t"))
      :esc (* "\\" (set "\"\\ntr"))
      :schar (+ :esc (* (not (set "\"\\\n\r")) (not "${") 1))
      :str (* "\"" (any :schar) "\"")
      :int (* (? "-") (some (range "09")))
      :kw (+ (* "true" (not (range "az" "AZ" "09" "__")))
             (* "false" (not (range "az" "AZ" "09" "__")))
             (* "null" (not (range "az" "AZ" "09" "__"))))
      :scalar (+ :str :kw :int)
      :list (* "[" :ws (? (* :scalar (any (* :ws1 :scalar)))) :ws "]")
      :main (* (+ :list :scalar) -1)}))

(def- binding-line-peg
  (peg/compile
    ~{:ws (any (set " \t"))
      :ident (* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") (set "_-"))))
      :esc (* "\\" (set "\"\\ntr"))
      :schar (+ :esc (* (not (set "\"\\\n\r")) (not "${") 1))
      :str (* "\"" (any :schar) "\"")
      :int (* (? "-") (some (range "09")))
      :kw (+ (* "true" (not (range "az" "AZ" "09" "__")))
             (* "false" (not (range "az" "AZ" "09" "__")))
             (* "null" (not (range "az" "AZ" "09" "__"))))
      :scalar (+ :str :kw :int)
      :list (* "[" :ws (? (* :scalar (any (* (some (set " \t")) :scalar)))) :ws "]")
      :lit (+ :list :scalar)
      :tail (* :ws (? (* "#" (any 1))))
      :main (* ':ws ':ident '(* :ws "=" :ws) ':lit ";" ':tail -1)}))

(defn- sha256-str
  [s]
  (def bin (or (common/which "sha256sum") (error "sha256sum not found on PATH")))
  (def r (common/run-proc [bin] :stdin-str s))
  (when (not= (get r :exit-code) 0)
    (error (string "sha256sum failed: " (get r :stderr))))
  (first (string/split " " (string/trim (get r :stdout)))))

(defn- mkdir-p
  [dir]
  (var acc (if (string/has-prefix? "/" dir) "/" ""))
  (each part (string/split "/" dir)
    (when (not= part "")
      (set acc (if (or (= acc "") (= acc "/")) (string acc part) (string acc "/" part)))
      (when (not (common/dir-exists? acc))
        (os/mkdir acc)))))

(defn- rm-rf
  [p]
  (def st (os/lstat p))
  (when st
    (if (= (get st :mode) :directory)
      (do
        (each entry (os/dir p)
          (rm-rf (common/path-join p entry)))
        (os/rmdir p))
      (os/rm p))))

(defn- nix-quote-str
  [s]
  (when (or (string/find "\n" s) (string/find "\r" s) (string/find "${" s))
    (error (string "unsafe single-line Nix string value: " s)))
  (def out @"\"")
  (each b s
    (cond
      (= b (chr "\\")) (buffer/push-string out "\\\\")
      (= b (chr "\"")) (buffer/push-string out "\\\"")
      (= b (chr "\t")) (buffer/push-string out "\\t")
      (buffer/push-byte out b)))
  (buffer/push-byte out (chr "\""))
  (string out))

(defn- format-nix-lit
  [v]
  (cond
    (or (nil? v) (= v :null)) "null"
    (= v true) "true"
    (= v false) "false"
    (number? v) (string v)
    (string? v) (nix-quote-str v)
    (or (array? v) (tuple? v))
    (if (= (length v) 0)
      "[]"
      (string "[ " (string/join (map format-nix-lit v) " ") " ]"))
    (error (string "cannot format value as single-line Nix literal: " (type v)))))

(defn- unquote-nix-str
  [lit]
  (if (and (>= (length lit) 2) (string/has-prefix? "\"" lit) (string/has-suffix? "\"" lit))
    (do
      (def inner (string/slice lit 1 (- (length lit) 1)))
      (def out @"")
      (var i 0)
      (while (< i (length inner))
        (def b (get inner i))
        (if (and (= b (chr "\\")) (< (+ i 1) (length inner)))
          (do
            (++ i)
            (case (get inner i)
              (chr "\"") (buffer/push-byte out (chr "\""))
              (chr "\\") (buffer/push-byte out (chr "\\"))
              (chr "t")  (buffer/push-byte out (chr "\t"))
              (chr "n")  (buffer/push-byte out (chr "\n"))
              (buffer/push-byte out (get inner i))))
          (buffer/push-byte out b))
        (++ i))
      (string out))
    nil))

(defn- parse-nix-str-list
  [lit]
  (def trimmed (string/trim lit))
  (when (not (and (string/has-prefix? "[" trimmed) (string/has-suffix? "]" trimmed)))
    (error (string "expected Nix list literal, got: " lit)))
  (def inner (string/trim (string/slice trimmed 1 (- (length trimmed) 1))))
  (if (= inner "")
    @[]
    (do
      (def out @[])
      (var i 0)
      (def n (length inner))
      (while (< i n)
        (while (and (< i n) (or (= (get inner i) (chr " ")) (= (get inner i) (chr "\t")))) (++ i))
        (when (>= i n) (break))
        (when (not= (get inner i) (chr "\""))
          (error (string "expected string element in list: " lit)))
        (def start i)
        (++ i)
        (while (and (< i n) (not= (get inner i) (chr "\"")))
          (when (= (get inner i) (chr "\\")) (++ i))
          (++ i))
        (when (>= i n) (error (string "unterminated string in list: " lit)))
        (++ i)
        (array/push out (unquote-nix-str (string/slice inner start i))))
      out)))

(defn analyze-file
  "Fail-closed `# --- config.h ---` redactor, strict single-line literal parser, and SHA-256 computer."
  [raw label]
  (when (string/find "\r" raw)
    (error (string label ": CR/CRLF line endings forbidden")))
  (def lines (string/split "\n" raw))
  (var in-block false)
  (var blocks 0)
  (def redacted @[])
  (def header-lines @[])
  (var start-idx nil)
  (var end-idx nil)
  (for idx 0 (length lines)
    (def ln (get lines idx))
    (def is-start (truthy? (peg/match start-marker-peg ln)))
    (def is-end   (truthy? (peg/match end-marker-peg ln)))
    (cond
      is-start
      (do
        (when in-block (error (string label ": nested # --- config.h --- marker")))
        (when (>= blocks 1) (error (string label ": multiple # --- config.h --- blocks forbidden (maxBlocksPerFile=1)")))
        (set in-block true)
        (++ blocks)
        (set start-idx idx)
        (array/push redacted config-sentinel))

      is-end
      (do
        (when (not in-block) (error (string label ": unmatched # --- /config.h --- marker")))
        (set in-block false)
        (set end-idx idx))

      in-block
      (array/push header-lines [idx ln])

      (array/push redacted ln)))
  (when in-block
    (error (string label ": unterminated # --- config.h --- block")))

  # Validate interior strictly against single-line Nix literal grammar
  (def bindings @{})
  (def order @[])
  (var saw-open false)
  (var saw-close false)
  (each [idx ln] header-lines
    (cond
      (truthy? (peg/match blank-or-cmt-peg ln)) nil
      (truthy? (peg/match defaults-open-peg ln))
      (do
        (when (or saw-open saw-close (> (length order) 0))
          (error (string label ":" (+ idx 1) ": unexpected defaults = { inside config.h")))
        (set saw-open true))
      (truthy? (peg/match defaults-close-peg ln))
      (do
        (when (or (not saw-open) saw-close)
          (error (string label ":" (+ idx 1) ": unmatched }; inside config.h")))
        (set saw-close true))
      (do
        (when saw-close
          (error (string label ":" (+ idx 1) ": unexpected trailing line after }; inside config.h")))
        (def m (peg/match binding-line-peg ln))
        (when (nil? m)
          (error (string label ":" (+ idx 1) ": disallowed non-literal syntax inside config.h: " (string/trim ln))))
        (def [indent k eq lit tail] m)
        (when (get bindings k)
          (error (string label ":" (+ idx 1) ": duplicate config.h key: " k)))
        (put bindings k {:line-idx idx :indent indent :eq eq :lit lit :tail tail})
        (array/push order k))))
  (when (and saw-open (not saw-close))
    (error (string label ": unterminated defaults = { inside config.h")))

  {:lines lines
   :has-header (= blocks 1)
   :start-idx start-idx
   :end-idx end-idx
   :bindings bindings
   :order order
   :sha256 (sha256-str raw)
   :body-sha256 (sha256-str (string/join redacted "\n"))
   :bytes (length raw)})

(defn- normalize-for-existing
  "Preserve string typing for all-digit knobs (e.g. umask=0077, zfsHostId=12345678)."
  [existing-lit raw-val]
  (cond
    (and (string/has-prefix? "\"" existing-lit)
         (not (string/has-prefix? "\"" raw-val))
         (not= raw-val "null"))
    (nix-quote-str raw-val)

    (truthy? (peg/match nix-lit-peg raw-val))
    raw-val

    (nix-quote-str raw-val)))

(defn patch-content
  "Patch single-line `# --- config.h ---` keys in `raw`, verifying literal grammar and invariant `bodySha256`."
  [raw label updates]
  (def info (analyze-file raw label))
  (when (and (> (length updates) 0) (not (get info :has-header)))
    (error (string label ": cannot patch file without # --- config.h --- header")))
  (def lines (array/slice (get info :lines)))
  (def bindings (get info :bindings))
  (each [k new-lit] updates
    (def entry (get bindings k))
    (when (nil? entry)
      (error (string label ": unknown config.h key '" k "'")))
    (def coerced (normalize-for-existing (get entry :lit) new-lit))
    (when (nil? (peg/match nix-lit-peg coerced))
      (error (string label ": invalid single-line Nix literal for '" k "': " coerced)))
    (put lines (get entry :line-idx)
         (string (get entry :indent) k (get entry :eq) coerced ";" (get entry :tail))))
  (def patched (string/join lines "\n"))
  (def after (analyze-file patched label))
  (when (not= (get after :body-sha256) (get info :body-sha256))
    (error (string label ": internal error — patch mutated bodySha256")))
  {:content patched :before info :after after})

(defn- load-catalog
  [repo-root catalog-path]
  (if catalog-path
    (json/decode (if (= catalog-path "-") (file/read stdin :all) (slurp catalog-path)))
    (do
      (def argv (array "nix-instantiate" ;(common/nix-store-args) "--eval" "--strict" "--json" "-E" "import ./bricks/appliances.nix"))
      (def r (common/run-proc argv :cwd repo-root))
      (when (not= (get r :exit-code) 0)
        (error (string "failed to evaluate bricks/appliances.nix:\n" (get r :stderr))))
      (json/decode (get r :stdout)))))

(def- hex64-peg (peg/compile ~(* (repeat 64 (+ (range "09") (range "af"))) -1)))
(def- bare-ident-peg (peg/compile ~(* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") (set "_-"))) -1)))

(defn- format-pkg-ref
  [pkg-name]
  (if (truthy? (peg/match bare-ident-peg pkg-name))
    (string "p." pkg-name)
    (string "p." (nix-quote-str pkg-name))))

(defn- derive-zfs-host-id
  [host-name disk-dev]
  (def h (string/slice (sha256-str (string "kikko-zfs-hostid:" host-name ":" disk-dev)) 0 8))
  (if (= h "8425e349") "a1b2c3d4" h))

(defn- build-vendored-flake-lock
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

(defn- render-flake-linked-nix
  [app-name host-name sys-arch kikko-url selected]
  (string/join
    ["{"
     (string "  description = " (nix-quote-str (string "Kikko flake-linked NixOS host (" app-name ")")) ";")
     ""
     "  inputs = {"
     "    nixpkgs.url = \"github:NixOS/nixpkgs/nixos-26.05\";"
     "    disko = {"
     "      url = \"github:nix-community/disko\";"
     "      inputs.nixpkgs.follows = \"nixpkgs\";"
     "    };"
     "    kikko = {"
     (string "      url = " (nix-quote-str kikko-url) ";")
     "      inputs.nixpkgs.follows = \"nixpkgs\";"
     "      inputs.disko.follows = \"disko\";"
     "    };"
     "  };"
     ""
     "  outputs = { nixpkgs, disko, kikko, ... }:"
     "    let"
     "      # --- config.h ---"
     (string "      hostName = " (nix-quote-str host-name) ";")
     (string "      system   = " (nix-quote-str sys-arch) ";")
     (string "      bricks   = " (format-nix-lit selected) ";")
     "      # --- /config.h ---"
     "    in"
     "    {"
     "      packages.${system}.disko = disko.packages.${system}.disko;"
     ""
     "      nixosConfigurations.${hostName} = nixpkgs.lib.nixosSystem {"
     "        inherit system;"
     "        modules = ["
     "          disko.nixosModules.disko"
     "          ./disko.nix"
     "          ./configuration.nix"
     "          ./kikko-bricks.nix"
     "        ] ++ map (b: kikko.nixosModules.${b}) bricks;"
     "      };"
     "    };"
     "}"
     ""]
    "\n"))

(defn- render-kikko-bricks-nix
  [catalog selected patches user-name selected-apps]
  (def out @[])
  (defn w [& xs] (array/push out (string ;xs)))
  (w "# kikko-bricks.nix — plain NixOS option wiring emitted by kikko-brick.janet (flake-linked mode)")
  (w "{ ... }:")
  (w "{")
  (each b selected
    (def root (get-in catalog ["bricks" b "optionRoot"]))
    (def kvs (sort-by first (pairs (get patches b))))
    (each [k v] kvs
      (w "  " root "." k " = " v ";")))
  (when (> (length selected-apps) 0)
    (w "")
    (w "  kikko.bricks.vmAppGuests.apps = {")
    (each aname selected-apps
      (def ca (get-in catalog ["isolation" "containedApps" aname]))
      (def sdir (get ca "sharedDirDefault"))
      (def eff-sdir (if (and (string? sdir) (> (length sdir) 0))
                      (string/replace-all "<user>" user-name sdir)
                      nil))
      (def pkgs-list (map format-pkg-ref (get ca "packages")))
      (w "    " aname " = {")
      (w "      uid                 = " (format-nix-lit (get ca "uid")) ";")
      (w "      cid                 = " (format-nix-lit (get ca "cid")) ";")
      (w "      allowUnfree         = " (format-nix-lit (get ca "allowUnfree")) ";")
      (w "      allowUnfreePackages = " (format-nix-lit (get ca "allowUnfreePackages")) ";")
      (w "      offline             = " (format-nix-lit (get ca "offline")) ";")
      (w "      ephemeral           = " (format-nix-lit (get ca "ephemeral")) ";")
      (w "      clipboardMode       = " (format-nix-lit (get ca "clipboardMode")) ";")
      (w "      audio               = " (format-nix-lit (get ca "audio")) ";")
      (w "      fido2               = " (format-nix-lit (get ca "fido2")) ";")
      (w "      urlBroker           = " (format-nix-lit (get ca "urlBroker")) ";")
      (w "      memoryMiB           = " (format-nix-lit (get ca "memoryMiB")) ";")
      (w "      vcpus               = " (format-nix-lit (get ca "vcpus")) ";")
      (w "      diskSizeGiB         = " (format-nix-lit (get ca "diskSizeGiB")) ";")
      (when eff-sdir
        (w "      sharedDir           = " (nix-quote-str eff-sdir) ";")
        (w "      sharedDirReadOnly   = " (format-nix-lit (get ca "sharedDirReadOnly")) ";"))
      (when-let [bc (get ca "borderColor")]
        (when (string? bc)
          (w "      borderColor         = " (nix-quote-str bc) ";")))
      (w "      command             = " (nix-quote-str (get ca "command")) ";")
      (w "      desktopName         = " (nix-quote-str (get ca "desktopName")) ";")
      (w "      packages            = p: [ " (string/join pkgs-list " ") " ];")
      (w "    };"))
    (w "  };"))
  (w "}")
  (w "")
  (string/join out "\n"))

(defn- subst-recovery-str
  [s subs]
  (var out s)
  (each [from to] subs
    (when (and from to (not= from to))
      (set out (string/replace-all from to out))))
  out)

(defn- render-recovery-md
  [prov disko-name disko-meta subs]
  (def rec (get disko-meta "recovery"))
  (def buf @"")
  (defn w [& xs] (each x xs (buffer/push-string buf x)) (buffer/push-string buf "\n"))
  (w "# Offline LiveUSB Recovery & Provenance (" (get prov "hostName") ")")
  (w "")
  (w "- **Stage**: `" (get prov "stage") "`")
  (w "- **Emit mode**: `" (or (get prov "emitMode") "vendored") "`")
  (w "- **Disko layout**: `" disko-name "` (`" (get disko-meta "filesystem") "`, encryption: `" (get rec "encryption") "`)")
  (w "- **Pinned `nixpkgs`**: `" (get-in prov ["pinnedInputs" "nixpkgs" "rev"]) "` (`" (get-in prov ["pinnedInputs" "nixpkgs" "narHash"]) "`)")
  (w "- **Pinned `disko`**: `" (get-in prov ["pinnedInputs" "disko" "rev"]) "` (`" (get-in prov ["pinnedInputs" "disko" "narHash"]) "`)")
  (w "- **`flake.lock` SHA-256**: `" (let [v (get prov "flakeLockSha256")] (if (or (nil? v) (= v :null)) "PENDING (run seal after nix flake lock)" v)) "`")
  (w "- **Installed `toplevel`**: `" (let [v (get prov "toplevelStorePath")] (if (or (nil? v) (= v :null)) "PENDING (run seal after nixos-install)" v)) "`")
  (w "- **Boot asset SHA-256**: `" (let [v (get prov "bootAssetSha256")] (if (or (nil? v) (= v :null)) "PENDING (run seal after nixos-install)" v)) "`")
  (when-let [allowlists (get prov "guestUnfreeAllowlists")]
    (when (and (dictionary? allowlists) (> (length allowlists) 0))
      (def parts (map (fn [[k vs]] (string k "=[" (string/join vs ",") "]")) (sort-by first (pairs allowlists))))
      (w "- **Guest unfree allowlists (Host remains 100% free)**: `" (string/join parts "; ") "`")))
  (def downgrades (or (get prov "acceptedDowngrades") {}))
  (if (and (dictionary? downgrades) (> (length downgrades) 0))
    (do
      (def dparts (map (fn [[k v]] (string k "=" v)) (sort-by first (pairs downgrades))))
      (w "- **Security policy downgrades (explicitly accepted)**: `" (string/join dparts "; ") "`"))
    (w "- **Security policy downgrades**: `none (all baseline invariants intact)`"))
  (when-let [pkgs (get rec "liveUsbPackages")]
    (when (and (indexed? pkgs) (> (length pkgs) 0))
      (w "- **LiveUSB tools**: `" (string/join pkgs "`, `") "`")))
  (w "")
  (w "## 1. Preflight (Zero Internet)")
  (w "```bash")
  (each s (get rec "preflightSteps") (w s))
  (w "```")
  (w "")
  (w "## 2. Unlock Storage")
  (w "```bash")
  (each s (get rec "unlockSteps") (w (subst-recovery-str s subs)))
  (w "```")
  (when-let [esc (get rec "bootEscapeHatch")]
    (when (and (string? esc) (> (length esc) 0))
      (w "")
      (w "> **Boot Escape Hatch**: " (subst-recovery-str esc subs))))
  (when-let [rep (get rec "repairHint")]
    (when (and (string? rep) (> (length rep) 0))
      (w "")
      (w "> **Repair Hint**: `" (subst-recovery-str rep subs) "`")))
  (w "")
  (w "## 3. Mount Target Under `/mnt`")
  (w "```bash")
  (def mounts (get rec "mounts"))
  (def root-m (first mounts))
  (w "sudo mount -t " (get root-m "fsType") " -o " (string/join (map |(subst-recovery-str $ subs) (get root-m "options")) ",")
     " " (subst-recovery-str (get root-m "device") subs) " " (get root-m "target"))
  (each s (get rec "preMountSteps") (w s))
  (for i 1 (length mounts)
    (def m (get mounts i))
    (w "sudo mount -t " (get m "fsType") " -o " (string/join (map |(subst-recovery-str $ subs) (get m "options")) ",")
       " " (subst-recovery-str (get m "device") subs) " " (get m "target")))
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
  (each s (get rec "teardownSteps") (w (subst-recovery-str s subs)))
  (w "```")
  (w "")
  (w "## 6. Emitted File `bodySha256` Digests")
  (each [rel entry] (sort-by first (pairs (get prov "vendoredBrickDigests")))
    (w "- `" rel "`: `bodySha256=" (get entry "bodySha256") "` (`localSha256=" (get entry "localSha256") "`)"))
  (string buf))

(defn- parse-set-spec
  [s]
  (def eq-idx (string/find "=" s))
  (when (or (nil? eq-idx) (= eq-idx 0))
    (error (string "invalid --set syntax (expected key=val): " s)))
  [(string/slice s 0 eq-idx) (string/slice s (+ eq-idx 1))])

(defn- normalize-set-lit
  [raw-val]
  raw-val)

(defn- canonical-path
  [p]
  (or (try (os/realpath p) ([_] nil))
      (error (string "cannot resolve canonical path: " p))))

(defn- ensure-out-of-band-path
  [tree-dir candidate label]
  (def lst (os/lstat candidate))
  (when (nil? lst)
    (error (string label " not found: " candidate)))
  (when (= (get lst :mode) :link)
    (error (string "refusing symlink for " label " ('" candidate "') (trust anchor must be a regular out-of-band file)")))
  (def c-dir (canonical-path tree-dir))
  (def c-cand (canonical-path candidate))
  (def c-parent (canonical-path (common/parent-dir candidate)))
  (def dir-pfx (if (= c-dir "/") "/" (string c-dir "/")))
  (when (or (= c-cand c-dir)
            (string/has-prefix? dir-pfx c-cand)
            (= c-parent c-dir)
            (string/has-prefix? dir-pfx c-parent))
    (error (string "refusing in-tree " label " ('" candidate "') inside target directory '" tree-dir
                   "' (trust anchor must live out-of-band)")))
  c-cand)

(defn- normalize-policy-ack-val
  [want-lit raw-val]
  (normalize-for-existing want-lit raw-val))

(defn- parse-ack-downgrades
  [raw-acks]
  (def out @{})
  (each spec (or raw-acks @[])
    (def [lhs rhs] (parse-set-spec spec))
    (def colon (string/find ":" lhs))
    (when (or (nil? colon) (= colon 0) (= colon (- (length lhs) 1)))
      (error (string "--ack-downgrade requires <brick>:<key>=<val>, got: " spec)))
    (put out lhs rhs))
  out)

(defn- extract-linked-overrides
  [raw]
  (def out @{})
  (each ln (string/split "\n" raw)
    (when-let [m (peg/match linked-opt-line-peg ln)]
      (put out (get m 0) (get m 1))))
  out)

(defn- enforce-security-policy
  [dir prov parsed catalog extra-acks]
  (def policy (or (when catalog (get-in catalog ["bootstrapContract" "securityPolicy"]))
                  (get prov "securityPolicy")
                  {}))
  (def emit-mode (or (get prov "emitMode") "vendored"))
  (def opt-roots
    (let [m @{}]
      (when (dictionary? (get prov "brickOptionRoots"))
        (each [k v] (pairs (get prov "brickOptionRoots")) (put m k v)))
      (when catalog
        (each [b meta] (pairs (get catalog "bricks"))
          (when-let [r (get meta "optionRoot")] (put m b r))))
      m))
  (def linked-ovs
    (if (= emit-mode "flake-linked")
      (let [kb (common/path-join dir "kikko-bricks.nix")]
        (if (common/file-exists? kb) (extract-linked-overrides (slurp kb)) @{}))
      @{}))
  (def recorded (or (get prov "acceptedDowngrades") {}))
  (def effective-acks @{})
  (each b (or (get prov "bricks") @[])
    (when-let [bpol (get policy b)]
      (each [k expected-val] (sort-by first (pairs bpol))
        (def want-lit (format-nix-lit expected-val))
        (def live-lit
          (if (= emit-mode "vendored")
            (let [bfile (string "bricks/" b ".nix")]
              (or (get-in parsed [bfile :bindings k :lit])
                  (error (string bfile ": missing securityPolicy baseline key '" k "'"))))
            (let [root (get opt-roots b)]
              (if (and root (get linked-ovs (string root "." k)))
                (get linked-ovs (string root "." k))
                want-lit))))
        (when (not= live-lit want-lit)
          (def ack-key (string b ":" k))
          (def raw-ack (or (get extra-acks ack-key) (get recorded ack-key)))
          (def norm-ack (when (string? raw-ack) (normalize-policy-ack-val want-lit raw-ack)))
          (when (not= norm-ack live-lit)
            (error (string "securityPolicy violation: " ack-key " is " live-lit
                           " (hardened baseline requires " want-lit "); pass --ack-downgrade "
                           ack-key "=" live-lit " to explicitly accept and record this downgrade")))
          (put effective-acks ack-key live-lit)))))
  effective-acks)

(defn- sign-provenance-file
  [dir sign-key]
  (when (not (common/file-exists? sign-key))
    (error (string "signing key not found: " sign-key)))
  (ensure-out-of-band-path dir sign-key "--sign-key")
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (def bin (or (common/which "ssh-keygen") (error "ssh-keygen not found on PATH")))
  (def r (common/run-proc [bin "-Y" "sign" "-f" sign-key "-n" sig-namespace prov-path]))
  (when (not= (get r :exit-code) 0)
    (error (string "ssh-keygen -Y sign failed: " (get r :stderr))))
  (def sig-path (string prov-path ".sig"))
  (when (not (common/file-exists? sig-path))
    (error (string "ssh-keygen -Y sign did not produce " sig-path)))
  sig-path)

(defn- verify-provenance-signature
  [dir allowed-signers principal]
  (when (or (nil? allowed-signers) (= allowed-signers ""))
    (error "signature verification requires --allowed-signers <file>"))
  (when (not (common/file-exists? allowed-signers))
    (error (string "allowed-signers file not found: " allowed-signers)))
  (ensure-out-of-band-path dir allowed-signers "--allowed-signers")
  (when (or (nil? principal) (= principal ""))
    (error "signature verification requires --principal <identity>"))
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (def sig-path (common/path-join dir "PROVENANCE.json.sig"))
  (when (not (common/file-exists? sig-path))
    (error (string "missing detached signature: " sig-path)))
  (def bin (or (common/which "ssh-keygen") (error "ssh-keygen not found on PATH")))
  (def prov-raw (slurp prov-path))
  (def r (common/run-proc [bin "-Y" "verify" "-f" allowed-signers "-I" principal "-n" sig-namespace "-s" sig-path]
                          :stdin-str prov-raw))
  (when (not= (get r :exit-code) 0)
    (error (string "detached OpenSSH signature verification FAILED for " prov-path ": "
                   (string/trim (string (get r :stdout) " " (get r :stderr))))))
  prov-raw)

(defn- cmd-emit
  [repo-root catalog opts]
  (def out-dir (or (get opts :out) (error "emit requires --out <dir>")))
  (def app-name (or (get opts :appliance) "bare"))
  (def app (or (get-in catalog ["appliances" app-name]) (error (string "unknown appliance: " app-name))))
  (def disko-name (or (get opts :disko) (get app "defaultDisko")))
  (def disko-meta (or (get-in catalog ["foundation" "diskoModules" disko-name]) (error (string "unknown disko layout: " disko-name))))
  (def host-name (or (get opts :host) "myhost"))
  (def user-name (or (get opts :user) "admin"))
  (def disk-dev  (or (get opts :disk) "/dev/nvme0n1"))
  (def sys-arch  (or (get opts :system) "x86_64-linux"))
  (def req-mode  (or (get opts :mode) "auto"))
  (def kikko-url (or (get opts :kikko-url) "github:vraelg/kikko"))
  (def extra-bricks (or (get opts :bricks) @[]))
  (def extra-apps   (or (get opts :apps) @[]))
  (def raw-sets (or (get opts :sets) @[]))
  (def raw-acks (parse-ack-downgrades (get opts :acks)))
  (when (not (or (= req-mode "auto") (= req-mode "vendored") (= req-mode "flake-linked")))
    (error (string "invalid --mode '" req-mode "' (expected auto, vendored, or flake-linked)")))

  # Resolve brick closure (appliance + --brick + --app implies vm-app-guests)
  (def selected @[])
  (def seen @{})
  (defn add-brick [bname]
    (when (not (get seen bname))
      (def bmeta (or (get-in catalog ["bricks" bname]) (error (string "unknown brick: " bname))))
      (each dep (get bmeta "implies") (add-brick dep))
      (put seen bname true)
      (array/push selected bname)))
  (each b (get app "bricks") (add-brick b))
  (each b extra-bricks (add-brick b))
  (when (> (length extra-apps) 0) (add-brick "vm-app-guests"))

  # Resolve containedApps (explicit --app overrides appliance defaults)
  (def selected-apps
    (if (> (length extra-apps) 0)
      extra-apps
      (or (get app "defaultContainedApps") @[])))
  (def guest-unfree-allowlists @{})
  (each aname selected-apps
    (def ca (or (get-in catalog ["isolation" "containedApps" aname])
                (error (string "unknown containedApp: " aname))))
    (when (not (get seen "vm-app-guests"))
      (error (string "containedApp '" aname "' requires brick vm-app-guests")))
    (def allow-pkgs (or (get ca "allowUnfreePackages") @[]))
    (when (and (get ca "allowUnfree") (> (length allow-pkgs) 0))
      (put guest-unfree-allowlists aname allow-pkgs)))

  # Check conflicts and whether any brick depends on the Rust workspace
  (var rust-brick nil)
  (each b selected
    (def bmeta (get-in catalog ["bricks" b]))
    (each c (get bmeta "conflicts")
      (when (get seen c) (error (string "brick conflict: " b " conflicts with " c))))
    (when (not (get bmeta "standaloneCopy"))
      (each tf (keys (get bmeta "transitiveFiles"))
        (when (or (= tf "pkgs/ipc-helpers.nix") (= tf "rust/Cargo.lock"))
          (set rust-brick [b tf])))))
  (when (and (= req-mode "vendored") rust-brick)
    (error (string "brick '" (first rust-brick) "' depends on the Rust workspace (" (get rust-brick 1)
                   ") and cannot be vendored standalone; use --mode flake-linked (or --mode auto)")))
  (def emit-mode (if (= req-mode "auto") (if rust-brick "flake-linked" "vendored") req-mode))

  # Build per-target patch maps
  (def patches @{"flake" @{} "disko" @{} "config" @{}})
  (each b selected (put patches b @{}))
  (put (get patches "flake")  "hostName" (nix-quote-str host-name))
  (put (get patches "flake")  "system"   (nix-quote-str sys-arch))
  (put (get patches "flake")  "bricks"   (format-nix-lit selected))
  (put (get patches "config") "hostName" (nix-quote-str host-name))
  (put (get patches "config") "user"     (nix-quote-str user-name))
  (put (get patches "disko")  "disk"     (nix-quote-str disk-dev))
  (when (= disko-name "zfs-native")
    (put (get patches "disko") "zfsHostId" (nix-quote-str (derive-zfs-host-id host-name disk-dev))))

  # Apply userKnob defaults from catalog
  (each b selected
    (def uk (get-in catalog ["bricks" b "userKnob"]))
    (when (and uk (not= uk :null))
      (put (get patches b) uk (format-nix-lit [user-name]))))

  # Helper: map full option path "<brick.optionRoot>.<knob>" -> [brick knob]
  (defn apply-opt-path [opt-path val]
    (each b selected
      (def root (get-in catalog ["bricks" b "optionRoot"]))
      (def pref (string root "."))
      (when (string/has-prefix? pref opt-path)
        (put (get patches b) (string/slice opt-path (length pref)) (format-nix-lit val)))))

  # Apply appliance whenBrickEnabled and catalog crossBrickRules
  (each [b ovs] (pairs (get app "whenBrickEnabled"))
    (when (get seen b)
      (each [op v] (pairs ovs) (apply-opt-path op v))))
  (each rule (get catalog "crossBrickRules")
    (when-let [wa (get rule "whenAll")]
      (when (all |(get seen $) wa)
        (each [op v] (pairs (get rule "set")) (apply-opt-path op v))))
    (when-let [wb (get rule "whenBrick")]
      (when (get seen wb)
        (when-let [ad (get rule "alignDisko")]
          (apply-opt-path (get ad "filesystemOption") (get disko-meta "filesystem"))
          (apply-opt-path (get ad "enableLvmOption")  (get disko-meta "enableLvm"))))))

  # Apply explicit --set target:key=val overrides last
  (each spec raw-sets
    (def [lhs rhs] (parse-set-spec spec))
    (def colon (string/find ":" lhs))
    (when (or (nil? colon) (= colon 0))
      (error (string "emit --set requires <target>:<key>=<val>, got: " spec)))
    (def target (string/slice lhs 0 colon))
    (def key    (string/slice lhs (+ colon 1)))
    (when (nil? (get patches target))
      (error (string "unknown --set target '" target "' (use flake, disko, config, or a selected brick)")))
    (put (get patches target) key (normalize-set-lit rhs)))

  # Materialize files and record provenance
  (mkdir-p out-dir)
  (def digests @{})
  (def transitive-digests @{})
  (def linked-digests @{})

  (defn emit-one [src-rel dst-rel target-key]
    (def raw (slurp (common/path-join repo-root src-rel)))
    (def kvs (sort-by first (pairs (get patches target-key))))
    (def res (patch-content raw src-rel kvs))
    (def dst-abs (common/path-join out-dir dst-rel))
    (mkdir-p (common/parent-dir dst-abs))
    (spit dst-abs (get res :content))
    (put digests dst-rel
         {"sourceRel"      src-rel
          "upstreamSha256" (get-in res [:before :sha256])
          "bodySha256"     (get-in res [:after :body-sha256])
          "localSha256"    (get-in res [:after :sha256])
          "allowedKeys"    (get-in res [:before :order])}))

  (defn emit-generated [gen-label dst-rel content]
    (def info (analyze-file content dst-rel))
    (def dst-abs (common/path-join out-dir dst-rel))
    (mkdir-p (common/parent-dir dst-abs))
    (spit dst-abs content)
    (put digests dst-rel
         {"sourceRel"      gen-label
          "upstreamSha256" (get info :sha256)
          "bodySha256"     (get info :body-sha256)
          "localSha256"    (get info :sha256)
          "allowedKeys"    (get info :order)}))

  (emit-one (get disko-meta "file")            "disko.nix"         "disko")
  (emit-one "templates/bare/configuration.nix" "configuration.nix" "config")

  (if (= emit-mode "vendored")
    (do
      (when (> (length selected) 0) (mkdir-p (common/path-join out-dir "bricks")))
      (emit-one "templates/bare/flake.nix" "flake.nix" "flake")
      (each b selected
        (def bmeta (get-in catalog ["bricks" b]))
        (emit-one (get bmeta "file") (string "bricks/" b ".nix") b)
        (each [trel tsha] (pairs (get bmeta "transitiveFiles"))
          (def raw (slurp (common/path-join repo-root trel)))
          (def dst (common/path-join out-dir trel))
          (mkdir-p (common/parent-dir dst))
          (spit dst raw)
          (put transitive-digests trel {"sha256" (sha256-str raw) "catalogSha256" tsha})))
      # Seed a valid v7 flake.lock pinned to Kikko's exact nixpkgs & disko nodes so offline builds and --strict-sealed work cleanly.
      (when-let [seed-lock (build-vendored-flake-lock repo-root)]
        (spit (common/path-join out-dir "flake.lock") (string (json/encode seed-lock) "\n"))))
    (do
      # Validate & type-coerce flake and per-brick patches against each source file's `# --- config.h ---`
      # so flake-linked `--set` obeys the exact same key allowlist and literal grammar as vendored mode.
      (def flake-res (patch-content (slurp (common/path-join repo-root "templates/bare/flake.nix"))
                                    "templates/bare/flake.nix"
                                    (sort-by first (pairs (get patches "flake")))))
      (def eff-host (or (unquote-nix-str (get-in flake-res [:after :bindings "hostName" :lit])) host-name))
      (def eff-sys  (or (unquote-nix-str (get-in flake-res [:after :bindings "system" :lit]))   sys-arch))
      (def validated-patches @{})
      (each b selected
        (def bmeta (get-in catalog ["bricks" b]))
        (def bfile (get bmeta "file"))
        (def kvs (sort-by first (pairs (get patches b))))
        (def res (patch-content (slurp (common/path-join repo-root bfile)) bfile kvs))
        (def vp @{})
        (each [k _] kvs
          (put vp k (get-in res [:after :bindings k :lit])))
        (put validated-patches b vp)
        (put linked-digests b {"file" bfile
                               "sha256" (get bmeta "sha256")
                               "bodySha256" (get bmeta "bodySha256")}))
      (emit-generated "generated:flake-linked/flake.nix" "flake.nix"
        (render-flake-linked-nix app-name eff-host eff-sys kikko-url selected))
      (emit-generated "generated:flake-linked/kikko-bricks.nix" "kikko-bricks.nix"
        (render-kikko-bricks-nix catalog selected validated-patches user-name selected-apps))))

  # Compute effective Disko knobs for RECOVERY.md & PROVENANCE.json parity
  (def disko-info (analyze-file (slurp (common/path-join out-dir "disko.nix")) "disko.nix"))
  (defn dval [k fallback]
    (if-let [e (get-in disko-info [:bindings k])]
      (or (unquote-nix-str (get e :lit)) (get e :lit))
      fallback))
  (def eff-mapper   (dval "mapperName"   "crypted-root"))
  (def eff-compress (dval "compress"     "zstd:3"))
  (def eff-vg       (dval "vgName"       "vg0"))
  (def eff-pool     (dval "poolName"     "rpool"))
  (def eff-thin     (dval "thinPoolName" "thinpool"))
  (def subs [["crypted-root" eff-mapper] ["zstd:3" eff-compress] ["vg0" eff-vg] ["thinpool" eff-thin] ["rpool" eff-pool]])
  (def rec (get disko-meta "recovery"))

  (def brick-opt-roots @{})
  (each b selected
    (when-let [r (get-in catalog ["bricks" b "optionRoot"])]
      (put brick-opt-roots b r)))
  (def sec-policy (or (get-in catalog ["bootstrapContract" "securityPolicy"]) {}))

  (def prov
    @{"schemaVersion"         2
      "stage"                 "emitted"
      "emitMode"              emit-mode
      "appliance"             app-name
      "hostName"              host-name
      "diskoLayout"           disko-name
      "bricks"                selected
      "containedApps"         selected-apps
      "pinnedInputs"          (get-in catalog ["bootstrapContract" "pinnedInputs"])
      "flakeLockSha256"       :null
      "toplevelStorePath"     :null
      "bootAssetSha256"       :null
      "recoveryMdSha256"      :null
      "acceptedDowngrades"    @{}
      "securityPolicy"        sec-policy
      "brickOptionRoots"      brick-opt-roots
      "vendoredBrickDigests"  digests
      "linkedBrickDigests"    linked-digests
      "transitiveDigests"     transitive-digests
      "recoverySpec"          {"filesystem" (get disko-meta "filesystem") "recovery" rec}
      "unlockSteps"           (map |(subst-recovery-str $ subs) (get rec "unlockSteps"))
      "mounts"                (map (fn [m]
                                     {"device"  (subst-recovery-str (get m "device") subs)
                                      "fsType"  (get m "fsType")
                                      "target"  (get m "target")
                                      "options" (map |(subst-recovery-str $ subs) (get m "options"))})
                                   (get rec "mounts"))
      "diskoMountCmd"         (get rec "diskoMountCmd")
      "teardownSteps"         (map |(subst-recovery-str $ subs) (get rec "teardownSteps"))
      "luksOrZpoolMetadata"   {"encryption" (get rec "encryption") "mapperName" eff-mapper "vgName" eff-vg "thinPoolName" eff-thin "poolName" eff-pool "compress" eff-compress}
      "guestUnfreeAllowlists" guest-unfree-allowlists})

  # Enforce declarative securityPolicy baseline on emitted files before writing PROVENANCE.json
  (def parsed-emitted @{})
  (each [rel _] (pairs digests)
    (put parsed-emitted rel (analyze-file (slurp (common/path-join out-dir rel)) rel)))
  (def eff-acks (enforce-security-policy out-dir prov parsed-emitted catalog raw-acks))
  (put prov "acceptedDowngrades" eff-acks)

  (def rec-md (render-recovery-md prov disko-name disko-meta subs))
  (put prov "recoveryMdSha256" (sha256-str rec-md))
  (spit (common/path-join out-dir "RECOVERY.md") rec-md)
  (spit (common/path-join out-dir "PROVENANCE.json") (string (json/encode prov) "\n"))
  prov)

(defn- catalog-body-sha
  [catalog src-rel]
  (or (get-in catalog ["bootstrapContract" "bareTemplateFiles" src-rel "bodySha256"])
      (some (fn [[_ v]] (when (= (get v "file") src-rel) (get v "bodySha256"))) (pairs (get catalog "bricks")))
      (some (fn [[_ v]] (when (= (get v "file") src-rel) (get v "bodySha256"))) (pairs (get catalog "diskoModules")))))

(defn- verify-flake-lock-inputs
  [lock-raw pinned-inputs]
  (def locked (try (json/decode lock-raw)
                   ([err] (error (string "flake.lock is not valid JSON: " err)))))
  (when (not (dictionary? locked))
    (error "flake.lock top-level JSON must be an object"))
  (def nodes (get locked "nodes"))
  (when (not (dictionary? nodes))
    (error "flake.lock missing required 'nodes' object"))
  (when (or (not (dictionary? pinned-inputs)) (= (length pinned-inputs) 0))
    (error "PROVENANCE.json missing non-empty pinnedInputs"))
  (each [iname expected] (pairs pinned-inputs)
    (def node (get nodes iname))
    (when (not (dictionary? node))
      (error (string "flake.lock missing required pinned input node '" iname "'")))
    (def l (get node "locked"))
    (when (not (dictionary? l))
      (error (string "flake.lock input '" iname "' missing 'locked' metadata")))
    (def rev (get l "rev"))
    (def nar (get l "narHash"))
    (when (or (not (string? rev)) (not= rev (get expected "rev")))
      (error (string "flake.lock input '" iname "' rev '" (or rev "nil") "' differs from pinnedInputs '" (get expected "rev") "'")))
    (when (or (not (string? nar)) (not= nar (get expected "narHash")))
      (error (string "flake.lock input '" iname "' narHash '" (or nar "nil") "' differs from pinnedInputs '" (get expected "narHash") "'"))))
  locked)

(defn- verify-core
  [dir prov catalog check-disko-sync?]
  (when (not (common/file-exists? (common/path-join dir "RECOVERY.md")))
    (error (string "missing RECOVERY.md in " dir)))

  # Check all 11 requiredRecoveryFields exist in PROVENANCE.json
  (when catalog
    (each req (get-in catalog ["bootstrapContract" "requiredRecoveryFields"])
      (when (not (has-key? prov req))
        (error (string "PROVENANCE.json missing requiredRecoveryField: " req)))))

  (def emit-mode (or (get prov "emitMode") "vendored"))

  # Verify every tracked file: strict literal grammar, exact allowedKeys set, bodySha256 vs PROVENANCE + catalog
  (def parsed @{})
  (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
    (def abs (common/path-join dir rel))
    (when (not (common/file-exists? abs))
      (error (string "missing emitted file: " rel)))
    (def info (analyze-file (slurp abs) rel))
    (put parsed rel info)
    (when (not= (get info :body-sha256) (get entry "bodySha256"))
      (error (string rel ": bodySha256 mismatch (expected " (get entry "bodySha256") ", got " (get info :body-sha256) ")")))
    (def src-rel (get entry "sourceRel"))
    (when (and catalog (string? src-rel) (not (string/has-prefix? "generated:" src-rel)))
      (def cat-sha (catalog-body-sha catalog src-rel))
      (when (and cat-sha (not= (get info :body-sha256) cat-sha))
        (error (string rel ": bodySha256 drifted from catalog for " src-rel))))
    (def allowed @{})
    (def allowed-list (or (get entry "allowedKeys") @[]))
    (each k allowed-list (put allowed k true))
    (def present @{})
    (each k (get info :order)
      (put present k true)
      (when (not (get allowed k))
        (error (string rel ": unauthorized config.h key '" k "'"))))
    (each k allowed-list
      (when (not (get present k))
        (error (string rel ": required config.h key '" k "' was deleted")))))

  # Verify transitive files against both PROVENANCE and catalogSha256
  (each [trel tentry] (pairs (or (get prov "transitiveDigests") {}))
    (def abs (common/path-join dir trel))
    (when (not (common/file-exists? abs))
      (error (string "missing transitive file: " trel)))
    (def actual (sha256-str (slurp abs)))
    (when (not= actual (get tentry "sha256"))
      (error (string trel ": transitive file sha256 mismatch")))
    (when (and catalog (get tentry "catalogSha256") (not= actual (get tentry "catalogSha256")))
      (error (string trel ": transitive file drifted from catalogSha256"))))

  # Cross-file consistency: vendoredBrickDigests completeness, hostName parity, and bricks list match
  (def p-bricks (or (get prov "bricks") @[]))
  (each req-rel ["flake.nix" "disko.nix" "configuration.nix"]
    (when (nil? (get parsed req-rel))
      (error (string "PROVENANCE.json vendoredBrickDigests missing required file '" req-rel "'"))))
  (if (= emit-mode "vendored")
    (each b p-bricks
      (def brel (string "bricks/" b ".nix"))
      (when (nil? (get parsed brel))
        (error (string "PROVENANCE.json vendoredBrickDigests missing required brick file '" brel "'"))))
    (when (nil? (get parsed "kikko-bricks.nix"))
      (error "PROVENANCE.json vendoredBrickDigests missing required flake-linked file 'kikko-bricks.nix'")))
  (def f-host (get-in parsed ["flake.nix" :bindings "hostName" :lit]))
  (def c-host (get-in parsed ["configuration.nix" :bindings "hostName" :lit]))
  (when (not= f-host c-host)
    (error (string "hostName desync: flake.nix=" f-host " vs configuration.nix=" c-host)))
  (def f-bricks (parse-nix-str-list (get-in parsed ["flake.nix" :bindings "bricks" :lit])))
  (if (= emit-mode "vendored")
    (each b f-bricks
      (when (not (common/file-exists? (common/path-join dir "bricks" (string b ".nix"))))
        (error (string "flake.nix lists brick '" b "' but bricks/" b ".nix is missing"))))
    (when (not (common/file-exists? (common/path-join dir "kikko-bricks.nix")))
      (error "flake-linked tree missing kikko-bricks.nix")))
  (when (not= (string/join f-bricks ",") (string/join p-bricks ","))
    (error (string "flake.nix bricks [" (string/join f-bricks ",") "] diverged from PROVENANCE.json [" (string/join p-bricks ",") "]")))

  (when check-disko-sync?
    # Verify live disko.nix config.h knobs match PROVENANCE.json luksOrZpoolMetadata & RECOVERY.md
    (def rec-md (slurp (common/path-join dir "RECOVERY.md")))
    (def meta (get prov "luksOrZpoolMetadata"))
    (def d-binds (get-in parsed ["disko.nix" :bindings]))
    (defn check-disko-sync [k]
      (when-let [e (get d-binds k)]
        (def live (or (unquote-nix-str (get e :lit)) (get e :lit)))
        (def want (get meta k))
        (when (and want (not= live want))
          (error (string "disko.nix " k "='" live "' diverged from PROVENANCE.json/RECOVERY.md ('" want "'); re-run seal")))))
    (each k ["mapperName" "vgName" "thinPoolName" "poolName" "compress"] (check-disko-sync k))
    (if (= (get meta "encryption") "zfs-native")
      (when (not (string/find (get meta "poolName") rec-md))
        (error (string "RECOVERY.md missing effective zpool name: " (get meta "poolName"))))
      (when (not (string/find (get meta "mapperName") rec-md))
        (error (string "RECOVERY.md missing effective LUKS mapperName: " (get meta "mapperName"))))))
  parsed)

(defn- cmd-verify
  [dir catalog strict-sealed? &opt vopts]
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (when (not (common/file-exists? prov-path))
    (error (string "missing PROVENANCE.json in " dir)))
  (def opts (or vopts {}))
  (def req-sig (truthy? (get opts :require-signature)))
  (def allowed-signers (get opts :allowed-signers))
  (def principal (get opts :principal))
  (def sig-requested (or req-sig (truthy? allowed-signers)))
  # Cryptographic signature verification ALWAYS implies strict-sealed enforcement so
  # verifying a signature can never leave localSha256 or flake.lock unverified.
  (def eff-strict (or strict-sealed? sig-requested))

  # Verify detached OpenSSH signature BEFORE parsing and decode those exact verified bytes (no TOCTOU).
  (def prov-raw
    (if sig-requested
      (verify-provenance-signature dir allowed-signers principal)
      (slurp prov-path)))

  (def prov (json/decode prov-raw))
  (when (and sig-requested (not= (get prov "stage") "sealed"))
    (error (string "signature verification requires PROVENANCE.json stage='sealed' (got '" (get prov "stage") "')")))
  (def parsed (verify-core dir prov catalog true))
  (enforce-security-policy dir prov parsed catalog @{})

  # Fail closed on missing/invalid/drifted recoveryMdSha256 (always populated by emit & seal)
  (def rec-sha (get prov "recoveryMdSha256"))
  (when (or (not (string? rec-sha)) (nil? (peg/match hex64-peg rec-sha)))
    (error "PROVENANCE.json missing valid 64-char hex recoveryMdSha256"))
  (when (not= (sha256-str (slurp (common/path-join dir "RECOVERY.md"))) rec-sha)
    (error "RECOVERY.md sha256 does not match PROVENANCE.json recoveryMdSha256 (recovery guide altered)"))

  # Strict sealed check (verifies exact localSha256 of every file + RECOVERY.md + flake.lock digest & pinned inputs)
  (when eff-strict
    (when (not= (get prov "stage") "sealed")
      (error (string "PROVENANCE.json stage is '" (get prov "stage") "' (expected 'sealed')")))
    (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
      (def info (get parsed rel))
      (when (not= (get info :sha256) (get entry "localSha256"))
        (error (string rel ": localSha256 mismatch under --strict-sealed (file edited after seal)"))))
    (each k ["flakeLockSha256" "toplevelStorePath" "bootAssetSha256" "recoveryMdSha256"]
      (def v (get prov k))
      (when (or (nil? v) (= v :null) (= v ""))
        (error (string "sealed provenance missing " k))))
    (when (nil? (peg/match hex64-peg (get prov "bootAssetSha256")))
      (error "sealed bootAssetSha256 must be 64 lowercase hex characters"))
    (def lock-p (common/path-join dir "flake.lock"))
    (when (not (common/file-exists? lock-p))
      (error "missing flake.lock for --strict-sealed verification"))
    (def lock-raw (slurp lock-p))
    (when (not= (sha256-str lock-raw) (get prov "flakeLockSha256"))
      (error "flake.lock sha256 does not match sealed flakeLockSha256"))
    (verify-flake-lock-inputs lock-raw (get prov "pinnedInputs")))
  true)

(defn- cmd-seal
  [dir catalog toplevel boot-sha &opt allow-lock-refresh? sopts]
  (def opts (or sopts {}))
  (def sign-key (get opts :sign-key))
  (def extra-acks (parse-ack-downgrades (get opts :acks)))
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (def lock-path (common/path-join dir "flake.lock"))
  (when (not (common/file-exists? prov-path)) (error "missing PROVENANCE.json"))
  (when (not (common/file-exists? lock-path)) (error "missing flake.lock — run `nix flake lock` first"))
  # Validate out-of-band signing key BEFORE mutating PROVENANCE.json or RECOVERY.md
  (when sign-key
    (ensure-out-of-band-path dir sign-key "--sign-key"))
  (when (or (nil? toplevel) (not (string/has-prefix? "/nix/store/" toplevel)))
    (error "seal requires --toplevel /nix/store/..."))
  (when (or (nil? boot-sha) (nil? (peg/match hex64-peg boot-sha)))
    (error "seal requires --boot-sha256 <64-lowercase-hex-chars>"))
  (def prov (json/decode (slurp prov-path)))
  # Run full core tamper/key/host/transitive checks AND securityPolicy enforcement BEFORE sealing
  (def parsed (verify-core dir prov catalog false))
  (def eff-acks (enforce-security-policy dir prov parsed catalog extra-acks))
  (put prov "acceptedDowngrades" eff-acks)

  # Verify flake.lock against pinnedInputs (or explicitly refresh pinnedInputs when --allow-lock-refresh)
  (def lock-raw (slurp lock-path))
  (if allow-lock-refresh?
    (do
      (def locked (try (json/decode lock-raw)
                       ([err] (error (string "flake.lock is not valid JSON: " err)))))
      (def nodes (get locked "nodes"))
      (when (not (dictionary? nodes)) (error "flake.lock missing 'nodes' object"))
      (def refreshed @{})
      (each [iname _] (pairs (or (get prov "pinnedInputs") {}))
        (def node (or (get nodes iname) (error (string "flake.lock missing input node '" iname "'"))))
        (def l (or (get node "locked") (error (string "flake.lock input '" iname "' missing 'locked'"))))
        (put refreshed iname {"owner" (get l "owner")
                              "repo" (get l "repo")
                              "ref" (get-in node ["original" "ref"])
                              "rev" (or (get l "rev") (error (string "flake.lock input '" iname "' missing rev")))
                              "narHash" (or (get l "narHash") (error (string "flake.lock input '" iname "' missing narHash")))}))
      (put prov "pinnedInputs" refreshed))
    (verify-flake-lock-inputs lock-raw (get prov "pinnedInputs")))

  # Refresh localSha256 of every tracked file and effective Disko metadata + recovery steps
  (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
    (def info (get parsed rel))
    (put entry "localSha256" (get info :sha256)))
  (def disko-info (get parsed "disko.nix"))
  (def m (get prov "luksOrZpoolMetadata"))
  (each k ["mapperName" "vgName" "thinPoolName" "poolName" "compress"]
    (when-let [e (get-in disko-info [:bindings k])]
      (put m k (or (unquote-nix-str (get e :lit)) (get e :lit)))))
  (def subs [["crypted-root" (get m "mapperName")]
             ["zstd:3"       (get m "compress")]
             ["vg0"          (get m "vgName")]
             ["thinpool"     (get m "thinPoolName")]
             ["rpool"        (get m "poolName")]])
  (def dn (get prov "diskoLayout"))
  (def dm (or (when catalog (get-in catalog ["foundation" "diskoModules" dn]))
              (get prov "recoverySpec")))
  (when (nil? dm)
    (error (string "cannot regenerate RECOVERY.md: missing catalog and PROVENANCE.json recoverySpec for " dn)))
  (def rec (get dm "recovery"))
  (put prov "unlockSteps" (map |(subst-recovery-str $ subs) (get rec "unlockSteps")))
  (put prov "mounts" (map (fn [mt]
                            {"device"  (subst-recovery-str (get mt "device") subs)
                             "fsType"  (get mt "fsType")
                             "target"  (get mt "target")
                             "options" (map |(subst-recovery-str $ subs) (get mt "options"))})
                          (get rec "mounts")))
  (put prov "teardownSteps" (map |(subst-recovery-str $ subs) (get rec "teardownSteps")))
  (put prov "stage" "sealed")
  (put prov "flakeLockSha256" (sha256-str lock-raw))
  (put prov "toplevelStorePath" toplevel)
  (put prov "bootAssetSha256" boot-sha)
  (def rec-md (render-recovery-md prov dn dm subs))
  (put prov "recoveryMdSha256" (sha256-str rec-md))
  (spit (common/path-join dir "RECOVERY.md") rec-md)
  (spit prov-path (string (json/encode prov) "\n"))
  # Post-seal self-check under --strict-sealed guarantees consistency BEFORE signing
  (cmd-verify dir catalog true)
  (when sign-key
    (sign-provenance-file dir sign-key))
  prov)

(defn- expect-err
  [label f]
  (var failed false)
  (try (f) ([_] (set failed true)))
  (when (not failed) (error (string "self-test expected failure for: " label))))

(defn- run-self-test
  [repo-root]
  (def cat (load-catalog repo-root nil))
  # 1. Byte-exact sha256 + bodySha256 parity across ALL 19 cataloged files
  (var checked 0)
  (defn check-catalog-file [rel meta]
    (def info (analyze-file (slurp (common/path-join repo-root rel)) rel))
    (when (not= (get info :sha256) (get meta "sha256"))
      (error (string "sha256 mismatch for " rel)))
    (when (not= (get info :body-sha256) (get meta "bodySha256"))
      (error (string "bodySha256 mismatch for " rel)))
    (when (not= (get info :has-header) (get meta "hasConfigHeader"))
      (error (string "hasConfigHeader mismatch for " rel)))
    (++ checked))
  (each [_ b] (pairs (get cat "bricks")) (check-catalog-file (get b "file") b))
  (each [_ d] (pairs (get cat "diskoModules")) (check-catalog-file (get d "file") d))
  (each [rel f] (pairs (get-in cat ["bootstrapContract" "bareTemplateFiles"])) (check-catalog-file rel f))
  (when (< checked 19) (error (string "expected >= 19 cataloged files, got " checked)))

  # 2. Fail-closed redactor & literal-smuggling negative cases
  (expect-err "nested"       |(analyze-file "a\n# --- config.h ---\n# --- config.h ---\n# --- /config.h ---\n" "t"))
  (expect-err "unmatched"    |(analyze-file "a\n# --- /config.h ---\n" "t"))
  (expect-err "unterminated" |(analyze-file "a\n# --- config.h ---\nx = 1;\n" "t"))
  (expect-err "dual-block"   |(analyze-file "# --- config.h ---\nx = 1;\n# --- /config.h ---\n# --- config.h ---\ny = 2;\n# --- /config.h ---\n" "t"))
  (expect-err "crlf"         |(analyze-file "# --- config.h ---\r\nx = 1;\r\n# --- /config.h ---\r\n" "t"))
  (expect-err "interp-smug"  |(analyze-file "# --- config.h ---\nx = \"${builtins.currentTime}\";\n# --- /config.h ---\n" "t"))
  (expect-err "expr-smug"    |(analyze-file "# --- config.h ---\nx = import ./evil.nix;\n# --- /config.h ---\n" "t"))

  # 3. End-to-end emit + verify + nix-instantiate --parse on server-airlock & laptop-minimal
  (def tmp-base (string "/tmp/kikko-brick-st-" (common/unique-tmp-tag)))
  (defer (rm-rf tmp-base)
    (def d1 (common/path-join tmp-base "server"))
    (cmd-emit repo-root cat {:out d1 :appliance "server-airlock" :host "bastion" :user "ops" :disk "/dev/vda"})
    (cmd-verify d1 cat false)
    (each rel (common/walk-files d1 (fn [r _] (string/has-suffix? ".nix" r)))
      (def pr (common/run-proc ["nix-instantiate" "--parse" (common/path-join d1 rel)]))
      (when (not= (get pr :exit-code) 0) (error (string "nix-instantiate --parse failed on " rel))))

    (def d2 (common/path-join tmp-base "laptop"))
    (cmd-emit repo-root cat {:out d2 :appliance "laptop-minimal" :disko "btrfs-luks2"
                             :bricks @["kernel-hardened"] :host "fieldbox" :user "ops" :disk "/dev/nvme1n1"
                             :sets @["disko:mapperName=vault-root"]})
    (cmd-verify d2 cat false)
    (def rec2 (slurp (common/path-join d2 "RECOVERY.md")))
    (when (or (not (string/find "vault-root" rec2)) (string/find "crypted-root" rec2))
      (error "RECOVERY.md failed mapperName substitution"))
    (def kh2 (analyze-file (slurp (common/path-join d2 "bricks/kernel-hardened.nix")) "kh"))
    (when (not= (get-in kh2 [:bindings "filesystem" :lit]) "\"btrfs\"")
      (error "crossBrickRules alignDisko did not align kernel-hardened.filesystem"))

    (def d3 (common/path-join tmp-base "app-hv"))
    (def p3 (cmd-emit repo-root cat {:out d3 :appliance "app-hypervisor" :host "workstation" :user "alice"
                                     :disk "/dev/nvme0n1" :kikko-url (string "path:" repo-root)
                                     :sets @["pam-hardening:umask=0077"]}))
    (when (not= (get p3 "emitMode") "flake-linked")
      (error "app-hypervisor did not auto-select flake-linked mode"))
    (when (not= (get-in p3 ["guestUnfreeAllowlists" "antigravity" 0]) "antigravity")
      (error "app-hypervisor did not populate guestUnfreeAllowlists for antigravity"))
    (when (not (string/find "kikko.bricks.pamHardening.umask = \"0077\";" (slurp (common/path-join d3 "kikko-bricks.nix"))))
      (error "flake-linked emit did not type-coerce pam-hardening:umask=0077 to quoted string"))
    (expect-err "flake-linked-unknown-key"
      |(cmd-emit repo-root cat {:out (common/path-join tmp-base "bad-fl") :appliance "app-hypervisor"
                                :sets @["pam-hardening:noSuchKnob=1"]}))
    (cmd-verify d3 cat false)
    (each rel (common/walk-files d3 (fn [r _] (string/has-suffix? ".nix" r)))
      (def pr (common/run-proc ["nix-instantiate" "--parse" (common/path-join d3 rel)]))
      (when (not= (get pr :exit-code) 0) (error (string "nix-instantiate --parse failed on app-hv " rel))))

    (def d4 (common/path-join tmp-base "zfs"))
    (cmd-emit repo-root cat {:out d4 :appliance "bare" :disko "zfs-native" :host "zbox" :user "ops" :disk "/dev/vda"})
    (cmd-verify d4 cat false)
    (def zd4 (analyze-file (slurp (common/path-join d4 "disko.nix")) "zfs-disko"))
    (when (= (get-in zd4 [:bindings "zfsHostId" :lit]) "\"8425e349\"")
      (error "zfs-native emit left colliding Minimal ISO hostId 8425e349"))

    # 4. Tamper, deleted-key & smuggling rejections
    (def p-pol (common/path-join d1 "bricks/polkit-ban.nix"))
    (def orig-pol (slurp p-pol))
    (spit p-pol (string orig-pol "\n# tampered\n"))
    (expect-err "body-tamper" |(cmd-verify d1 cat false))
    (spit p-pol orig-pol)

    (def p-pam (common/path-join d1 "bricks/pam-hardening.nix"))
    (def orig-pam (slurp p-pam))
    (spit p-pam (string/replace "umask               = \"0027\";" "umask               = \"${builtins.currentTime}\";" orig-pam))
    (expect-err "header-smuggle" |(cmd-verify d1 cat false))
    (spit p-pam (string/replace "    umask               = \"0027\";" "    # deleted key" orig-pam))
    (expect-err "deleted-config-key" |(cmd-verify d1 cat false))
    (spit p-pam orig-pam)

    (def p-cfg (common/path-join d1 "configuration.nix"))
    (def orig-cfg (slurp p-cfg))
    (spit p-cfg (string/replace "hostName              = \"bastion\";" "hostName              = \"drifted\";" orig-cfg))
    (expect-err "host-desync" |(cmd-verify d1 cat false))
    (spit p-cfg orig-cfg)

    (def p-tr (common/path-join d2 "lib/kernels.nix"))
    (def orig-tr (slurp p-tr))
    (spit p-tr (string orig-tr "\n# drift\n"))
    (expect-err "transitive-tamper" |(cmd-verify d2 cat false))
    (spit p-tr orig-tr)

    # 5. Refuse explicit --mode vendored on Rust-workspace non-standalone brick
    (expect-err "rust-brick-vendor"
      |(cmd-emit repo-root cat {:out (common/path-join tmp-base "bad") :mode "vendored" :appliance "bare" :bricks @["vm-gui-wayland"]}))

    # 6. Type-preserving patch, fail-closed flake.lock checks, strict hex boot-sha256, and offline seal (catalog=nil)
    (def p-pam2 (common/path-join d1 "bricks/pam-hardening.nix"))
    (def patched-pam (patch-content (slurp p-pam2) "pam-hardening.nix" [["umask" "0077"]]))
    (when (not= (get-in patched-pam [:after :bindings "umask" :lit]) "\"0077\"")
      (error "patch-content failed to keep all-digit string knob quoted (umask=0077)"))
    (spit p-pam2 (get patched-pam :content))

    (def lock-p (common/path-join d1 "flake.lock"))
    (when (not (common/file-exists? lock-p))
      (error "vendored emit did not seed pinned flake.lock"))
    (def good-lock (slurp lock-p))
    (def good-top "/nix/store/00000000000000000000000000000000-nixos-system-bastion")
    (def good-sha "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

    (expect-err "unsealed-strict" |(cmd-verify d1 cat true))
    (expect-err "bad-boot-hex"    |(cmd-seal d1 nil good-top "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"))
    (expect-err "upper-boot-hex"  |(cmd-seal d1 nil good-top "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"))

    # Fail-closed flake.lock negative cases (corrupt JSON, missing nodes, bad rev, bad narHash)
    (spit lock-p "{not-json")
    (expect-err "corrupt-lock-seal" |(cmd-seal d1 nil good-top good-sha))
    (spit lock-p "{\"version\":7}\n")
    (expect-err "empty-lock-seal" |(cmd-seal d1 nil good-top good-sha))
    (def bad-rev-lock (string/replace (get-in cat ["bootstrapContract" "pinnedInputs" "nixpkgs" "rev"]) "0000000000000000000000000000000000000000" good-lock))
    (spit lock-p bad-rev-lock)
    (expect-err "bad-rev-lock-seal" |(cmd-seal d1 nil good-top good-sha))
    (def bad-nar-lock (string/replace (get-in cat ["bootstrapContract" "pinnedInputs" "nixpkgs" "narHash"]) "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" good-lock))
    (spit lock-p bad-nar-lock)
    (expect-err "bad-nar-lock-seal" |(cmd-seal d1 nil good-top good-sha))
    (spit lock-p good-lock)

    # Edit disko.nix mapperName before offline seal (catalog = nil!) and verify RECOVERY.md + PROVENANCE.json refresh
    (def p-disk1 (common/path-join d1 "disko.nix"))
    (spit p-disk1 (get (patch-content (slurp p-disk1) "disko.nix" [["mapperName" "sealed-luks"]]) :content))
    (cmd-seal d1 nil good-top good-sha)
    (cmd-verify d1 nil true)
    (cmd-verify d1 cat true)
    (def rec1 (slurp (common/path-join d1 "RECOVERY.md")))
    (when (or (not (string/find "sealed-luks" rec1)) (string/find "crypted-root" rec1))
      (error "offline cmd-seal (catalog=nil) failed to regenerate RECOVERY.md with updated mapperName"))

    # Explicit --allow-lock-refresh re-pins pinnedInputs cleanly
    (spit lock-p bad-rev-lock)
    (expect-err "mutated-lock-strict" |(cmd-verify d1 nil true))
    (cmd-seal d1 nil good-top good-sha true)
    (cmd-verify d1 nil true)
    (spit lock-p good-lock)
    (cmd-seal d1 nil good-top good-sha true)

    # Post-seal config.h edit preserves bodySha256 but must fail --strict-sealed localSha256
    (def sealed-pam (slurp p-pam2))
    (spit p-pam2 (get (patch-content sealed-pam "pam-hardening.nix" [["umask" "0027"]]) :content))
    (expect-err "post-seal-header-tamper" |(cmd-verify d1 cat true))
    (spit p-pam2 sealed-pam)

    # 7. RECOVERY.md tamper detection via recoveryMdSha256
    (def rec-p (common/path-join d1 "RECOVERY.md"))
    (def sealed-rec (slurp rec-p))
    (spit rec-p (string sealed-rec "\n# poisoned recovery step\n"))
    (expect-err "recovery-md-tamper" |(cmd-verify d1 nil true))
    (spit rec-p sealed-rec)
    (cmd-verify d1 nil true)

    # 8. Declarative securityPolicy enforcement & explicit --ack-downgrade tracking
    (expect-err "silent-polkit-downgrade-emit"
      |(cmd-emit repo-root cat {:out (common/path-join tmp-base "bad-sec-1") :appliance "server-airlock"
                                :sets @["polkit-ban:enable=false"]}))
    (expect-err "silent-ssh-password-downgrade-emit"
      |(cmd-emit repo-root cat {:out (common/path-join tmp-base "bad-sec-2") :appliance "server-airlock"
                                :sets @["ssh-sftp-airlock:passwordAuth=true"]}))
    (expect-err "silent-linked-downgrade-emit"
      |(cmd-emit repo-root cat {:out (common/path-join tmp-base "bad-sec-3") :appliance "app-hypervisor"
                                :sets @["vm-gui-wayland:isolateFido2Uid=false"]}))
    (def d-ack (common/path-join tmp-base "ack-downgrade"))
    (def p-ack (cmd-emit repo-root cat {:out d-ack :appliance "server-airlock"
                                        :sets @["ssh-sftp-airlock:passwordAuth=true"]
                                        :acks @["ssh-sftp-airlock:passwordAuth=true"]}))
    (when (not= (get-in p-ack ["acceptedDowngrades" "ssh-sftp-airlock:passwordAuth"]) "true")
      (error "acceptedDowngrades did not record explicit --ack-downgrade"))
    (when (not (string/find "ssh-sftp-airlock:passwordAuth=true" (slurp (common/path-join d-ack "RECOVERY.md"))))
      (error "RECOVERY.md did not surface accepted security policy downgrade"))
    (cmd-verify d-ack cat false)
    # Post-emit silent downgrade (without --ack-downgrade) must fail BOTH verify and seal
    (def p-ssh (common/path-join d1 "bricks/ssh-sftp-airlock.nix"))
    (def orig-ssh (slurp p-ssh))
    (spit p-ssh (get (patch-content orig-ssh "ssh-sftp-airlock.nix" [["passwordAuth" "true"]]) :content))
    (expect-err "post-emit-silent-downgrade-verify" |(cmd-verify d1 cat false))
    (expect-err "post-emit-silent-downgrade-seal"   |(cmd-seal d1 cat good-top good-sha))
    (spit p-ssh orig-ssh)
    (cmd-verify d1 cat true)

    # 9. Detached OpenSSH signature (ssh-keygen -Y sign/verify, namespace kikko-provenance-v1)
    (when-let [ssh-keygen (common/which "ssh-keygen")]
      (def oob-dir (common/path-join tmp-base "oob-trust"))
      (mkdir-p oob-dir)
      (def priv-key (common/path-join oob-dir "id_ed25519"))
      (def kr (common/run-proc [ssh-keygen "-q" "-t" "ed25519" "-N" "" "-f" priv-key]))
      (when (not= (get kr :exit-code) 0)
        (error (string "ssh-keygen ephemeral test key failed: " (get kr :stderr))))
      (def pub-line (string/trim (slurp (string priv-key ".pub"))))
      (def allowed-oob (common/path-join oob-dir "allowed_signers"))
      (spit allowed-oob (string "kikko-test " pub-line "\n"))

      # Reject in-tree signing key
      (def in-tree-key (common/path-join d1 "in-tree-key"))
      (spit in-tree-key (slurp priv-key))
      (expect-err "in-tree-sign-key" |(cmd-seal d1 nil good-top good-sha false {:sign-key in-tree-key}))
      (os/rm in-tree-key)

      # Seal + sign with out-of-band key -> verify passes
      (cmd-seal d1 nil good-top good-sha false {:sign-key priv-key})
      (cmd-verify d1 nil true {:allowed-signers allowed-oob :principal "kikko-test" :require-signature true})

      # Reject in-tree allowed_signers AND in-tree symlink pointing out-of-band
      (def in-tree-signers (common/path-join d1 "allowed_signers"))
      (spit in-tree-signers (slurp allowed-oob))
      (expect-err "in-tree-allowed-signers"
        |(cmd-verify d1 nil true {:allowed-signers in-tree-signers :principal "kikko-test" :require-signature true}))
      (os/rm in-tree-signers)
      (def sym-signers (common/path-join d1 "sym_signers"))
      (common/run-proc ["ln" "-s" allowed-oob sym-signers])
      (expect-err "in-tree-symlink-allowed-signers"
        |(cmd-verify d1 nil true {:allowed-signers sym-signers :principal "kikko-test" :require-signature true}))
      (os/rm sym-signers)

      # Signature verification MUST imply strict-sealed (localSha256 + flake.lock) even when strict-sealed? = false
      (spit p-pam2 (get (patch-content sealed-pam "pam-hardening.nix" [["umask" "0027"]]) :content))
      (expect-err "sig-implies-strict-local-sha"
        |(cmd-verify d1 nil false {:allowed-signers allowed-oob :principal "kikko-test" :require-signature true}))
      (spit p-pam2 sealed-pam)
      (spit lock-p bad-rev-lock)
      (expect-err "sig-implies-strict-flake-lock"
        |(cmd-verify d1 nil false {:allowed-signers allowed-oob :principal "kikko-test" :require-signature true}))
      (spit lock-p good-lock)

      # Reject wrong principal, tampered PROVENANCE.json, tampered RECOVERY.md, and unsealed tree
      (expect-err "wrong-sig-principal"
        |(cmd-verify d1 nil true {:allowed-signers allowed-oob :principal "other-id" :require-signature true}))
      (def prov-p (common/path-join d1 "PROVENANCE.json"))
      (def sealed-prov-raw (slurp prov-p))
      (spit prov-p (string sealed-prov-raw " "))
      (expect-err "tampered-signed-provenance"
        |(cmd-verify d1 nil true {:allowed-signers allowed-oob :principal "kikko-test" :require-signature true}))
      (spit prov-p sealed-prov-raw)
      (expect-err "unsealed-require-signature"
        |(cmd-verify d2 nil false {:allowed-signers allowed-oob :principal "kikko-test" :require-signature true}))
      (cmd-verify d1 nil true {:allowed-signers allowed-oob :principal "kikko-test" :require-signature true})))
  (print (string "[PASS] kikko-brick.janet --self-test (" checked " cataloged files byte-verified + vendored/flake-linked/securityPolicy/recoveryMdSha256/ssh-sig/offline-seal checks passed).")))

(defn main
  [& argv]
  (def args (array/slice argv 1))
  (when (= (length args) 0)
    (eprint "Usage: kikko-brick.janet <list|inspect|patch|emit|verify|seal|--self-test> [options]")
    (os/exit 1))
  (def cmd (first args))
  (def rest (array/slice args 1))
  (def repo-root (try (common/find-repo-root) ([_] (os/cwd))))
  (case cmd
    "--self-test" (run-self-test repo-root)

    "list"
    (do
      (var cat-p nil)
      (var i 0)
      (while (< i (length rest))
        (when (= (get rest i) "--catalog") (++ i) (set cat-p (get rest i)))
        (++ i))
      (def cat (load-catalog repo-root cat-p))
      (print (json/encode {"schemaVersion" (get cat "schemaVersion")
                           "appliances"    (sort (keys (get cat "appliances")))
                           "diskoModules"  (sort (keys (get cat "diskoModules")))
                           "foundation"    (sort (keys (get-in cat ["foundation" "bricks"])))
                           "isolation"     (sort (keys (get-in cat ["isolation" "bricks"])))
                           "containedApps" (sort (keys (get-in cat ["isolation" "containedApps"])))})))

    "inspect"
    (do
      (def f (or (first rest) (error "inspect requires <file.nix>")))
      (def info (analyze-file (slurp f) f))
      (def kv @{})
      (each k (get info :order) (put kv k (get-in info [:bindings k :lit])))
      (print (json/encode {"file" f "hasConfigHeader" (get info :has-header)
                           "sha256" (get info :sha256) "bodySha256" (get info :body-sha256)
                           "bytes" (get info :bytes) "keys" kv})))

    "patch"
    (do
      (def f (or (first rest) (error "patch requires <file.nix>")))
      (def sets @[])
      (var in-place false)
      (var i 1)
      (while (< i (length rest))
        (case (get rest i)
          "--set"      (do (++ i) (def [k v] (parse-set-spec (get rest i))) (array/push sets [k (normalize-set-lit v)]))
          "--in-place" (set in-place true)
          (error (string "unknown patch flag: " (get rest i))))
        (++ i))
      (def res (patch-content (slurp f) f sets))
      (if in-place (spit f (get res :content)) (prin (get res :content))))

    "emit"
    (do
      (def opts @{:bricks @[] :apps @[] :sets @[] :acks @[]})
      (var cat-p nil)
      (var i 0)
      (while (< i (length rest))
        (case (get rest i)
          "--out"           (do (++ i) (put opts :out (get rest i)))
          "--appliance"     (do (++ i) (put opts :appliance (get rest i)))
          "--disko"         (do (++ i) (put opts :disko (get rest i)))
          "--brick"         (do (++ i) (array/push (get opts :bricks) (get rest i)))
          "--app"           (do (++ i) (array/push (get opts :apps) (get rest i)))
          "--mode"          (do (++ i) (put opts :mode (get rest i)))
          "--system"        (do (++ i) (put opts :system (get rest i)))
          "--kikko-url"     (do (++ i) (put opts :kikko-url (get rest i)))
          "--host"          (do (++ i) (put opts :host (get rest i)))
          "--user"          (do (++ i) (put opts :user (get rest i)))
          "--disk"          (do (++ i) (put opts :disk (get rest i)))
          "--set"           (do (++ i) (array/push (get opts :sets) (get rest i)))
          "--ack-downgrade" (do (++ i) (array/push (get opts :acks) (get rest i)))
          "--catalog"       (do (++ i) (set cat-p (get rest i)))
          (error (string "unknown emit flag: " (get rest i))))
        (++ i))
      (def prov (cmd-emit repo-root (load-catalog repo-root cat-p) opts))
      (print (json/encode {"ok" true "out" (get opts :out) "emitMode" (get prov "emitMode")
                           "stage" (get prov "stage") "bricks" (get prov "bricks")
                           "containedApps" (get prov "containedApps")
                           "recoveryMdSha256" (get prov "recoveryMdSha256")
                           "acceptedDowngrades" (get prov "acceptedDowngrades")})))

    "verify"
    (do
      (def dir (or (first rest) (error "verify requires <dir>")))
      (var cat-p nil)
      (var strict false)
      (def vopts @{})
      (var i 1)
      (while (< i (length rest))
        (case (get rest i)
          "--catalog"           (do (++ i) (set cat-p (get rest i)))
          "--strict-sealed"     (set strict true)
          "--allowed-signers"   (do (++ i) (put vopts :allowed-signers (get rest i)))
          "--principal"         (do (++ i) (put vopts :principal (get rest i)))
          "--require-signature" (put vopts :require-signature true)
          (error (string "unknown verify flag: " (get rest i))))
        (++ i))
      (def cat (if cat-p (load-catalog repo-root cat-p) (try (load-catalog repo-root nil) ([_] nil))))
      (cmd-verify dir cat strict vopts)
      (print (json/encode {"ok" true "dir" dir "strictSealed" strict
                           "signatureVerified" (truthy? (or (get vopts :require-signature) (get vopts :allowed-signers)))})))

    "seal"
    (do
      (def dir (or (first rest) (error "seal requires <dir>")))
      (var toplevel nil)
      (var boot-sha nil)
      (var cat-p nil)
      (var allow-lock-refresh false)
      (def sopts @{:acks @[]})
      (var i 1)
      (while (< i (length rest))
        (case (get rest i)
          "--toplevel"           (do (++ i) (set toplevel (get rest i)))
          "--boot-sha256"        (do (++ i) (set boot-sha (get rest i)))
          "--allow-lock-refresh" (set allow-lock-refresh true)
          "--sign-key"           (do (++ i) (put sopts :sign-key (get rest i)))
          "--ack-downgrade"      (do (++ i) (array/push (get sopts :acks) (get rest i)))
          "--catalog"            (do (++ i) (set cat-p (get rest i)))
          (error (string "unknown seal flag: " (get rest i))))
        (++ i))
      (def cat (if cat-p (load-catalog repo-root cat-p) (try (load-catalog repo-root nil) ([_] nil))))
      (def prov (cmd-seal dir cat toplevel boot-sha allow-lock-refresh sopts))
      (print (json/encode {"ok" true "stage" (get prov "stage")
                           "flakeLockSha256" (get prov "flakeLockSha256")
                           "recoveryMdSha256" (get prov "recoveryMdSha256")
                           "signed" (truthy? (get sopts :sign-key))})))

    (error (string "unknown subcommand: " cmd))))
