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
  (w "- **Disko layout**: `" disko-name "` (`" (get disko-meta "filesystem") "`, encryption: `" (get rec "encryption") "`)")
  (w "- **Pinned `nixpkgs`**: `" (get-in prov ["pinnedInputs" "nixpkgs" "rev"]) "` (`" (get-in prov ["pinnedInputs" "nixpkgs" "narHash"]) "`)")
  (w "- **Pinned `disko`**: `" (get-in prov ["pinnedInputs" "disko" "rev"]) "` (`" (get-in prov ["pinnedInputs" "disko" "narHash"]) "`)")
  (w "- **`flake.lock` SHA-256**: `" (let [v (get prov "flakeLockSha256")] (if (or (nil? v) (= v :null)) "PENDING (run seal after nix flake lock)" v)) "`")
  (w "- **Installed `toplevel`**: `" (let [v (get prov "toplevelStorePath")] (if (or (nil? v) (= v :null)) "PENDING (run seal after nixos-install)" v)) "`")
  (w "- **Boot asset SHA-256**: `" (let [v (get prov "bootAssetSha256")] (if (or (nil? v) (= v :null)) "PENDING (run seal after nixos-install)" v)) "`")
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
  (w "## 6. Vendored Brick `bodySha256` Digests")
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
  (def extra-bricks (or (get opts :bricks) @[]))
  (def raw-sets (or (get opts :sets) @[]))

  # Resolve brick closure (appliance + --brick + implies) and verify conflicts & copyability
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
  (each b selected
    (def bmeta (get-in catalog ["bricks" b]))
    (each c (get bmeta "conflicts")
      (when (get seen c) (error (string "brick conflict: " b " conflicts with " c))))
    (when (not (get bmeta "standaloneCopy"))
      (each tf (keys (get bmeta "transitiveFiles"))
        (when (or (= tf "pkgs/ipc-helpers.nix") (= tf "rust/Cargo.lock"))
          (error (string "brick '" b "' depends on the Rust workspace (" tf ") and cannot be vendored standalone; use flake-linked mode or pass custom packages.*"))))))

  # Build per-target patch maps
  (def patches @{"flake" @{} "disko" @{} "config" @{}})
  (each b selected (put patches b @{}))
  (put (get patches "flake")  "hostName" (nix-quote-str host-name))
  (put (get patches "flake")  "bricks"   (format-nix-lit selected))
  (put (get patches "config") "hostName" (nix-quote-str host-name))
  (put (get patches "config") "user"     (nix-quote-str user-name))
  (put (get patches "disko")  "disk"     (nix-quote-str disk-dev))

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
  (when (> (length selected) 0) (mkdir-p (common/path-join out-dir "bricks")))
  (def digests @{})
  (def transitive-digests @{})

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

  (emit-one "templates/bare/flake.nix"         "flake.nix"         "flake")
  (emit-one (get disko-meta "file")            "disko.nix"         "disko")
  (emit-one "templates/bare/configuration.nix" "configuration.nix" "config")
  (each b selected
    (def bmeta (get-in catalog ["bricks" b]))
    (emit-one (get bmeta "file") (string "bricks/" b ".nix") b)
    (each [trel tsha] (pairs (get bmeta "transitiveFiles"))
      (def raw (slurp (common/path-join repo-root trel)))
      (def dst (common/path-join out-dir trel))
      (mkdir-p (common/parent-dir dst))
      (spit dst raw)
      (put transitive-digests trel {"sha256" (sha256-str raw) "catalogSha256" tsha})))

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

  (def prov
    {"schemaVersion"        1
     "stage"                "emitted"
     "appliance"            app-name
     "hostName"             host-name
     "diskoLayout"          disko-name
     "bricks"               selected
     "pinnedInputs"         (get-in catalog ["bootstrapContract" "pinnedInputs"])
     "flakeLockSha256"      :null
     "toplevelStorePath"    :null
     "bootAssetSha256"      :null
     "vendoredBrickDigests" digests
     "transitiveDigests"    transitive-digests
     "unlockSteps"          (map |(subst-recovery-str $ subs) (get rec "unlockSteps"))
     "mounts"               (map (fn [m]
                                   {"device"  (subst-recovery-str (get m "device") subs)
                                    "fsType"  (get m "fsType")
                                    "target"  (get m "target")
                                    "options" (map |(subst-recovery-str $ subs) (get m "options"))})
                                 (get rec "mounts"))
     "diskoMountCmd"        (get rec "diskoMountCmd")
     "teardownSteps"        (map |(subst-recovery-str $ subs) (get rec "teardownSteps"))
     "luksOrZpoolMetadata"  {"encryption" (get rec "encryption") "mapperName" eff-mapper "vgName" eff-vg "thinPoolName" eff-thin "poolName" eff-pool "compress" eff-compress}
     "guestUnfreeAllowlists" {}})

  (spit (common/path-join out-dir "PROVENANCE.json") (string (json/encode prov) "\n"))
  (spit (common/path-join out-dir "RECOVERY.md") (render-recovery-md prov disko-name disko-meta subs))
  prov)

(defn- catalog-body-sha
  [catalog src-rel]
  (or (get-in catalog ["bootstrapContract" "bareTemplateFiles" src-rel "bodySha256"])
      (some (fn [[_ v]] (when (= (get v "file") src-rel) (get v "bodySha256"))) (pairs (get catalog "bricks")))
      (some (fn [[_ v]] (when (= (get v "file") src-rel) (get v "bodySha256"))) (pairs (get catalog "diskoModules")))))

(defn- cmd-verify
  [dir catalog strict-sealed?]
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (when (not (common/file-exists? prov-path))
    (error (string "missing PROVENANCE.json in " dir)))
  (def prov (json/decode (slurp prov-path)))
  (when (not (common/file-exists? (common/path-join dir "RECOVERY.md")))
    (error (string "missing RECOVERY.md in " dir)))

  # Check all 11 requiredRecoveryFields exist in PROVENANCE.json
  (when catalog
    (each req (get-in catalog ["bootstrapContract" "requiredRecoveryFields"])
      (when (not (has-key? prov req))
        (error (string "PROVENANCE.json missing requiredRecoveryField: " req)))))

  # Verify every vendored file: strict literal grammar, allowed keys, bodySha256 vs PROVENANCE + catalog
  (def parsed @{})
  (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
    (def abs (common/path-join dir rel))
    (when (not (common/file-exists? abs))
      (error (string "missing emitted file: " rel)))
    (def info (analyze-file (slurp abs) rel))
    (put parsed rel info)
    (when (not= (get info :body-sha256) (get entry "bodySha256"))
      (error (string rel ": bodySha256 mismatch (expected " (get entry "bodySha256") ", got " (get info :body-sha256) ")")))
    (when catalog
      (def cat-sha (catalog-body-sha catalog (get entry "sourceRel")))
      (when (and cat-sha (not= (get info :body-sha256) cat-sha))
        (error (string rel ": bodySha256 drifted from catalog for " (get entry "sourceRel")))))
    (def allowed @{})
    (each k (get entry "allowedKeys") (put allowed k true))
    (each k (get info :order)
      (when (not (get allowed k))
        (error (string rel ": unauthorized config.h key '" k "'")))))

  # Verify transitive files
  (each [trel tentry] (pairs (or (get prov "transitiveDigests") {}))
    (def abs (common/path-join dir trel))
    (when (not (common/file-exists? abs))
      (error (string "missing transitive file: " trel)))
    (def actual (sha256-str (slurp abs)))
    (when (not= actual (get tentry "sha256"))
      (error (string trel ": transitive file sha256 mismatch"))))

  # Cross-file consistency: flake.nix:hostName == configuration.nix:hostName & bricks list matches
  (def f-host (get-in parsed ["flake.nix" :bindings "hostName" :lit]))
  (def c-host (get-in parsed ["configuration.nix" :bindings "hostName" :lit]))
  (when (not= f-host c-host)
    (error (string "hostName desync: flake.nix=" f-host " vs configuration.nix=" c-host)))
  (def f-bricks (parse-nix-str-list (get-in parsed ["flake.nix" :bindings "bricks" :lit])))
  (each b f-bricks
    (when (not (common/file-exists? (common/path-join dir "bricks" (string b ".nix"))))
      (error (string "flake.nix lists brick '" b "' but bricks/" b ".nix is missing"))))
  (def p-bricks (or (get prov "bricks") @[]))
  (when (not= (string/join f-bricks ",") (string/join p-bricks ","))
    (error (string "flake.nix bricks [" (string/join f-bricks ",") "] diverged from PROVENANCE.json [" (string/join p-bricks ",") "]")))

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
      (error (string "RECOVERY.md missing effective LUKS mapperName: " (get meta "mapperName")))))

  # Strict sealed check (verifies exact localSha256 of every file + flake.lock digest & pinned inputs)
  (when strict-sealed?
    (when (not= (get prov "stage") "sealed")
      (error (string "PROVENANCE.json stage is '" (get prov "stage") "' (expected 'sealed')")))
    (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
      (def info (get parsed rel))
      (when (not= (get info :sha256) (get entry "localSha256"))
        (error (string rel ": localSha256 mismatch under --strict-sealed (file edited after seal)"))))
    (each k ["flakeLockSha256" "toplevelStorePath" "bootAssetSha256"]
      (def v (get prov k))
      (when (or (nil? v) (= v :null) (= v ""))
        (error (string "sealed provenance missing " k))))
    (def lock-p (common/path-join dir "flake.lock"))
    (when (not (common/file-exists? lock-p))
      (error "missing flake.lock for --strict-sealed verification"))
    (def lock-raw (slurp lock-p))
    (when (not= (sha256-str lock-raw) (get prov "flakeLockSha256"))
      (error "flake.lock sha256 does not match sealed flakeLockSha256"))
    (when-let [locked (try (json/decode lock-raw) ([_] nil))]
      (when-let [nodes (get locked "nodes")]
        (each [iname expected] (pairs (or (get prov "pinnedInputs") {}))
          (when-let [node (get nodes iname)]
            (def rev (get-in node ["locked" "rev"]))
            (when (and rev (not= rev (get expected "rev")))
              (error (string "flake.lock input '" iname "' rev '" rev "' differs from pinnedInputs '" (get expected "rev") "'"))))))))
  true)

(defn- cmd-seal
  [dir catalog toplevel boot-sha]
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (def lock-path (common/path-join dir "flake.lock"))
  (when (not (common/file-exists? prov-path)) (error "missing PROVENANCE.json"))
  (when (not (common/file-exists? lock-path)) (error "missing flake.lock — run `nix flake lock` first"))
  (when (or (nil? toplevel) (not (string/has-prefix? "/nix/store/" toplevel)))
    (error "seal requires --toplevel /nix/store/..."))
  (when (or (nil? boot-sha) (not= (length boot-sha) 64))
    (error "seal requires --boot-sha256 <64-hex-chars>"))
  (def prov (json/decode (slurp prov-path)))
  # Refresh localSha256 of every vendored file and effective Disko metadata before sealing
  (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
    (def abs (common/path-join dir rel))
    (when (not (common/file-exists? abs)) (error (string "missing emitted file during seal: " rel)))
    (def info (analyze-file (slurp abs) rel))
    (when (not= (get info :body-sha256) (get entry "bodySha256"))
      (error (string rel ": refusing to seal file with mutated bodySha256")))
    (put entry "localSha256" (get info :sha256)))
  (def disko-info (analyze-file (slurp (common/path-join dir "disko.nix")) "disko.nix"))
  (def m (get prov "luksOrZpoolMetadata"))
  (each k ["mapperName" "vgName" "thinPoolName" "poolName" "compress"]
    (when-let [e (get-in disko-info [:bindings k])]
      (put m k (or (unquote-nix-str (get e :lit)) (get e :lit)))))
  (put prov "stage" "sealed")
  (put prov "flakeLockSha256" (sha256-str (slurp lock-path)))
  (put prov "toplevelStorePath" toplevel)
  (put prov "bootAssetSha256" boot-sha)
  (spit prov-path (string (json/encode prov) "\n"))
  (when catalog
    (def dn (get prov "diskoLayout"))
    (def dm (get-in catalog ["foundation" "diskoModules" dn]))
    (def subs [["crypted-root" (get m "mapperName")] ["zstd:3" (get m "compress")] ["vg0" (get m "vgName")] ["thinpool" (get m "thinPoolName")] ["rpool" (get m "poolName")]])
    (spit (common/path-join dir "RECOVERY.md") (render-recovery-md prov dn dm subs)))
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

    # 4. Tamper & smuggling rejections
    (def p-pol (common/path-join d1 "bricks/polkit-ban.nix"))
    (def orig-pol (slurp p-pol))
    (spit p-pol (string orig-pol "\n# tampered\n"))
    (expect-err "body-tamper" |(cmd-verify d1 cat false))
    (spit p-pol orig-pol)

    (def p-pam (common/path-join d1 "bricks/pam-hardening.nix"))
    (def orig-pam (slurp p-pam))
    (spit p-pam (string/replace "umask               = \"0027\";" "umask               = \"${builtins.currentTime}\";" orig-pam))
    (expect-err "header-smuggle" |(cmd-verify d1 cat false))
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

    # 5. Refuse vendoring Rust-workspace non-standalone brick
    (expect-err "rust-brick-vendor"
      |(cmd-emit repo-root cat {:out (common/path-join tmp-base "bad") :appliance "bare" :bricks @["vm-gui-wayland"]}))

    # 6. Type-preserving all-digit string patch + Seal + --strict-sealed lifecycle
    (def p-pam2 (common/path-join d1 "bricks/pam-hardening.nix"))
    (def patched-pam (patch-content (slurp p-pam2) "pam-hardening.nix" [["umask" "0077"]]))
    (when (not= (get-in patched-pam [:after :bindings "umask" :lit]) "\"0077\"")
      (error "patch-content failed to keep all-digit string knob quoted (umask=0077)"))
    (spit p-pam2 (get patched-pam :content))

    (spit (common/path-join d1 "flake.lock") "{\"version\":7}\n")
    (expect-err "unsealed-strict" |(cmd-verify d1 cat true))
    (cmd-seal d1 cat "/nix/store/00000000000000000000000000000000-nixos-system-bastion"
              "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
    (cmd-verify d1 cat true)

    # Post-seal config.h edit preserves bodySha256 but must fail --strict-sealed localSha256
    (def sealed-pam (slurp p-pam2))
    (spit p-pam2 (get (patch-content sealed-pam "pam-hardening.nix" [["umask" "0027"]]) :content))
    (expect-err "post-seal-header-tamper" |(cmd-verify d1 cat true))
    (spit p-pam2 sealed-pam))
  (print (string "[PASS] kikko-brick.janet --self-test (" checked " cataloged files byte-verified + emit/patch/verify/tamper/seal checks passed).")))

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
                           "isolation"     (sort (keys (get-in cat ["isolation" "bricks"])))})))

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
      (def opts @{:bricks @[] :sets @[]})
      (var cat-p nil)
      (var i 0)
      (while (< i (length rest))
        (case (get rest i)
          "--out"       (do (++ i) (put opts :out (get rest i)))
          "--appliance" (do (++ i) (put opts :appliance (get rest i)))
          "--disko"     (do (++ i) (put opts :disko (get rest i)))
          "--brick"     (do (++ i) (array/push (get opts :bricks) (get rest i)))
          "--host"      (do (++ i) (put opts :host (get rest i)))
          "--user"      (do (++ i) (put opts :user (get rest i)))
          "--disk"      (do (++ i) (put opts :disk (get rest i)))
          "--set"       (do (++ i) (array/push (get opts :sets) (get rest i)))
          "--catalog"   (do (++ i) (set cat-p (get rest i)))
          (error (string "unknown emit flag: " (get rest i))))
        (++ i))
      (def prov (cmd-emit repo-root (load-catalog repo-root cat-p) opts))
      (print (json/encode {"ok" true "out" (get opts :out) "stage" (get prov "stage") "bricks" (get prov "bricks")})))

    "verify"
    (do
      (def dir (or (first rest) (error "verify requires <dir>")))
      (var cat-p nil)
      (var strict false)
      (var i 1)
      (while (< i (length rest))
        (case (get rest i)
          "--catalog"       (do (++ i) (set cat-p (get rest i)))
          "--strict-sealed" (set strict true)
          (error (string "unknown verify flag: " (get rest i))))
        (++ i))
      (def cat (if cat-p (load-catalog repo-root cat-p) (try (load-catalog repo-root nil) ([_] nil))))
      (cmd-verify dir cat strict)
      (print (json/encode {"ok" true "dir" dir "strictSealed" strict})))

    "seal"
    (do
      (def dir (or (first rest) (error "seal requires <dir>")))
      (var toplevel nil)
      (var boot-sha nil)
      (var cat-p nil)
      (var i 1)
      (while (< i (length rest))
        (case (get rest i)
          "--toplevel"    (do (++ i) (set toplevel (get rest i)))
          "--boot-sha256" (do (++ i) (set boot-sha (get rest i)))
          "--catalog"     (do (++ i) (set cat-p (get rest i)))
          (error (string "unknown seal flag: " (get rest i))))
        (++ i))
      (def cat (if cat-p (load-catalog repo-root cat-p) (try (load-catalog repo-root nil) ([_] nil))))
      (def prov (cmd-seal dir cat toplevel boot-sha))
      (print (json/encode {"ok" true "stage" (get prov "stage") "flakeLockSha256" (get prov "flakeLockSha256")})))

    (error (string "unknown subcommand: " cmd))))
