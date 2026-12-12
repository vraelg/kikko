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

(def- config-sentinel    "# --- config.h (redacted) ---")
(def- sig-namespace      "kikko-provenance-v1")
(def- seal-sig-namespace "kikko-seal-v1")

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

(def- kb-args-peg      (peg/compile ~(* (any (set " \t")) "{" (any (set " \t")) "..." (any (set " \t")) "}:" (any (set " \t")) (? (* "#" (any 1))) -1)))
(def- kb-open-peg      (peg/compile ~(* (any (set " \t")) "{" (any (set " \t")) (? (* "#" (any 1))) -1)))
(def- kb-close-peg     (peg/compile ~(* (any (set " \t")) "}" (any (set " \t")) (? (* "#" (any 1))) -1)))
(def- kb-apps-open-peg (peg/compile ~(* (any (set " \t")) "kikko.bricks.vmAppGuests.apps" (any (set " \t")) "=" (any (set " \t")) "{" (any (set " \t")) (? (* "#" (any 1))) -1)))
(def- kb-app-open-peg
  (peg/compile
    ~(* (any (set " \t"))
        '(* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") (set "_-"))))
        (any (set " \t")) "=" (any (set " \t")) "{" (any (set " \t")) (? (* "#" (any 1))) -1)))
(def- kb-app-pkgs-peg
  (peg/compile
    ~{:ws (any (set " \t"))
      :ws1 (some (set " \t"))
      :ident (* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") (set "_-"))))
      :esc (* "\\" (set "\"\\ntr"))
      :schar (+ :esc (* (not (set "\"\\\n\r")) (not "${") 1))
      :str (* "\"" (any :schar) "\"")
      :pkg (* "p." (+ :ident :str))
      :main (* :ws "packages" :ws "=" :ws "p:" :ws "[" :ws (? (* :pkg (any (* :ws1 :pkg)))) :ws "];" :ws (? (* "#" (any 1))) -1)}))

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

  {:raw (string raw)
   :lines lines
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
  (when-let [kp (get-in prov ["pinnedInputs" "kikko"])]
    (when (dictionary? kp)
      (w "- **Pinned `kikko`**: `" (or (get kp "rev") (get kp "path") "unknown") "` (`" (get kp "narHash") "`)")))
  (w "- **`flake.lock` SHA-256**: `" (let [v (get prov "flakeLockSha256")] (if (or (nil? v) (= v :null)) "PENDING (run seal after nix flake lock)" v)) "`")
  (when-let [hw (get prov "hardwareConfigSha256")]
    (when (and (string? hw) (> (length hw) 0))
      (w "- **`hardware-configuration.nix` SHA-256**: `" hw "`")))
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
  (w "")
  (w "## 7. Zero-Kikko Cryptographic Verification (Stock CLI Only)")
  (w "Verify every sealed declarative file, boot asset, and `/persist/static` tree at 3am using ONLY stock OpenSSH, coreutils, tar, diffutils, and libarchive (zero Kikko code required):")
  (w "```bash")
  (w "# 1. Verify detached Ed25519 signature over SHA256SUMS (out-of-band allowed_signers on USB/paper):")
  (w "ssh-keygen -Y verify -f /media/usb/allowed_signers -I kikko-operator -n kikko-seal-v1 -s SHA256SUMS.sig < SHA256SUMS")
  (w "# 2. Verify every tracked file, PROVENANCE.json, RECOVERY.md, flake.lock, and baseline.tar:")
  (w "sha256sum -c --strict SHA256SUMS")
  (w "# 3. Inspect exact drift against the sealed declarative baseline (plain POSIX tar + diff):")
  (w "TMP=$(mktemp -d) && tar -xf baseline.tar -C \"$TMP\" && LC_ALL=C diff -ruN --no-dereference \"$TMP\" . ; rm -rf \"$TMP\"")
  (w "# 4. Optional: verify /boot (BOOT.sha256) and /persist/static excl. ./nixos (PERSIST-STATIC.mtree via stock bsdtar):")
  (w "[ -f BOOT.sha256 ] && (cd /boot && sha256sum -c --strict /etc/nixos/BOOT.sha256)")
  (w "[ -f PERSIST-STATIC.mtree ] && (cd /persist/static && LC_ALL=C bsdtar --format mtree --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C sort | diff -u /etc/nixos/PERSIST-STATIC.mtree -)")
  (w "```")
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

(defn- lexical-abs-path
  [p]
  (def abs (if (string/has-prefix? "/" p) p (common/path-join (os/cwd) p)))
  (def segs @[])
  (each part (string/split "/" abs)
    (cond
      (or (= part "") (= part ".")) nil
      (= part "..") (when (> (length segs) 0) (array/pop segs))
      (array/push segs part)))
  (if (= (length segs) 0)
    "/"
    (string "/" (string/join segs "/"))))

(defn- ensure-out-of-band-path
  [tree-dir candidate label]
  (when (or (nil? candidate) (= candidate ""))
    (error (string label " path must be non-empty")))
  (def lex-cand (lexical-abs-path candidate))
  (def lex-dir  (lexical-abs-path tree-dir))
  (def c-dir    (canonical-path tree-dir))
  (def lex-dir-pfx (if (= lex-dir "/") "/" (string lex-dir "/")))
  (def c-dir-pfx   (if (= c-dir "/") "/" (string c-dir "/")))
  # 1. Reject lexical containment inside target directory BEFORE following any symlinks
  (when (or (= lex-cand lex-dir)
            (string/has-prefix? lex-dir-pfx lex-cand)
            (= lex-cand c-dir)
            (string/has-prefix? c-dir-pfx lex-cand))
    (error (string "refusing in-tree " label " ('" candidate "') inside target directory '" tree-dir
                   "' (trust anchor must live out-of-band)")))
  # 2. Walk EVERY ancestor component from / down to candidate, rejecting any symlink (no ancestor TOCTOU)
  (var acc "")
  (each part (string/split "/" lex-cand)
    (when (not= part "")
      (set acc (string acc "/" part))
      (def st (os/lstat acc))
      (when (nil? st)
        (error (string label " not found (missing path component '" acc "'): " candidate)))
      (when (= (get st :mode) :link)
        (error (string "refusing symlink component '" acc "' in " label " ('" candidate
                       "') (trust anchor and all ancestor directories must be real non-symlink paths)")))))
  # 3. Require final target to be a regular file
  (def lst (os/lstat lex-cand))
  (when (or (nil? lst) (not= (get lst :mode) :file))
    (error (string label " must be a regular file: " candidate)))
  # 4. Also verify canonical realpath is outside target directory
  (def c-cand (canonical-path lex-cand))
  (def c-parent (canonical-path (common/parent-dir lex-cand)))
  (when (or (= c-cand c-dir)
            (string/has-prefix? c-dir-pfx c-cand)
            (= c-parent c-dir)
            (string/has-prefix? c-dir-pfx c-parent))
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

(defn- parse-kikko-bricks-nix
  "Strict fail-closed parser for generated flake-linked `kikko-bricks.nix`; rejects arbitrary Nix, nested brick attrsets, `lib.mkForce`, and `imports`."
  [raw]
  (when (string/find "\r" raw)
    (error "kikko-bricks.nix: CR/CRLF line endings forbidden"))
  (def overrides @{})
  (var state :header)
  (var saw-apps false)
  (def seen-apps @{})
  (var cur-app nil)
  (var seen-app-keys @{})
  (def lines (string/split "\n" raw))
  (for idx 0 (length lines)
    (def ln (get lines idx))
    (def lno (+ idx 1))
    (when (not (truthy? (peg/match blank-or-cmt-peg ln)))
      (case state
        :header
        (if (truthy? (peg/match kb-args-peg ln))
          (set state :expect-open)
          (error (string "kikko-bricks.nix:" lno ": expected '{ ... }:', got: " (string/trim ln))))

        :expect-open
        (if (truthy? (peg/match kb-open-peg ln))
          (set state :top)
          (error (string "kikko-bricks.nix:" lno ": expected '{', got: " (string/trim ln))))

        :top
        (cond
          (truthy? (peg/match kb-close-peg ln))
          (set state :done)

          (truthy? (peg/match kb-apps-open-peg ln))
          (do
            (when saw-apps
              (error (string "kikko-bricks.nix:" lno ": duplicate kikko.bricks.vmAppGuests.apps block")))
            (set saw-apps true)
            (set state :apps))

          (when-let [m (peg/match linked-opt-line-peg ln)]
            (def path (get m 0))
            (def lit  (get m 1))
            (when (not (string/has-prefix? "kikko.bricks." path))
              (error (string "kikko-bricks.nix:" lno ": unauthorized non-brick option path '" path "'")))
            (when (has-key? overrides path)
              (error (string "kikko-bricks.nix:" lno ": duplicate option binding '" path "'")))
            (put overrides path lit)
            true)
          nil

          (error (string "kikko-bricks.nix:" lno ": disallowed syntax in kikko-bricks.nix (nested attrsets, lib.mkForce, and imports are forbidden): " (string/trim ln))))

        :apps
        (cond
          (truthy? (peg/match defaults-close-peg ln))
          (set state :top)

          (when-let [m (peg/match kb-app-open-peg ln)]
            (def aname (get m 0))
            (when (get seen-apps aname)
              (error (string "kikko-bricks.nix:" lno ": duplicate app '" aname "' in vmAppGuests.apps")))
            (put seen-apps aname true)
            (set cur-app aname)
            (set seen-app-keys @{})
            (set state :app-body)
            true)
          nil

          (error (string "kikko-bricks.nix:" lno ": disallowed syntax inside vmAppGuests.apps: " (string/trim ln))))

        :app-body
        (cond
          (truthy? (peg/match defaults-close-peg ln))
          (do
            (set cur-app nil)
            (set state :apps))

          (truthy? (peg/match kb-app-pkgs-peg ln))
          (do
            (when (get seen-app-keys "packages")
              (error (string "kikko-bricks.nix:" lno ": duplicate 'packages' key in app '" cur-app "'")))
            (put seen-app-keys "packages" true))

          (when-let [m (peg/match binding-line-peg ln)]
            (def k (get m 1))
            (when (get seen-app-keys k)
              (error (string "kikko-bricks.nix:" lno ": duplicate key '" k "' in app '" cur-app "'")))
            (put seen-app-keys k true)
            true)
          nil

          (error (string "kikko-bricks.nix:" lno ": disallowed syntax in app '" cur-app "': " (string/trim ln))))

        :done
        (error (string "kikko-bricks.nix:" lno ": unexpected trailing content after closing '}': " (string/trim ln))))))
  (when (not= state :done)
    (error (string "kikko-bricks.nix: unterminated module structure (ended in state " state ")")))
  overrides)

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
      (let [raw (or (get-in parsed ["kikko-bricks.nix" :raw])
                    (error "flake-linked policy enforcement requires parsed kikko-bricks.nix"))]
        (parse-kikko-bricks-nix raw))
      @{}))
  (def recorded (or (get prov "acceptedDowngrades") {}))
  (def effective-acks @{})
  # Fail closed if a required brick of the declared catalog appliance was silently omitted.
  (def sel-set @{})
  (each b (or (get prov "bricks") @[]) (put sel-set b true))
  (when (and catalog (string? (get prov "appliance")))
    (when-let [app-meta (get-in catalog ["appliances" (get prov "appliance")])]
      (each req-b (or (get app-meta "bricks") @[])
        (when (not (get sel-set req-b))
          (def ack-key (string "appliance:omit-" req-b))
          (def raw-ack (or (get extra-acks ack-key) (get recorded ack-key)))
          (when (not= raw-ack "true")
            (error (string "securityPolicy violation: required appliance brick '" req-b
                           "' was omitted from appliance '" (get prov "appliance")
                           "'; pass --ack-downgrade " ack-key "=true to explicitly accept")))
          (put effective-acks ack-key "true")))))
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
        (def stricter-ok?
          (or (and (= b "pam-hardening") (= k "umask") (= live-lit "\"0077\""))
              (and (= b "pam-hardening") (= k "faillockDeny")
                   (let [n (scan-number live-lit)] (and (number? n) (>= n 1) (<= n 5))))))
        (when (and (not= live-lit want-lit) (not stricter-ok?))
          (def ack-key (string b ":" k))
          (def raw-ack (or (get extra-acks ack-key) (get recorded ack-key)))
          (def norm-ack (when (string? raw-ack) (normalize-policy-ack-val want-lit raw-ack)))
          (when (not= norm-ack live-lit)
            (error (string "securityPolicy violation: " ack-key " is " live-lit
                           " (hardened baseline requires " want-lit "); pass --ack-downgrade "
                           ack-key "=" live-lit " to explicitly accept and record this downgrade")))
          (put effective-acks ack-key live-lit)))))
  effective-acks)

(defn- sign-file-ssh
  [dir target-name ns sign-key]
  (def safe-key (ensure-out-of-band-path dir sign-key "--sign-key"))
  (def target-path (common/path-join dir target-name))
  (def sig-path (string target-path ".sig"))
  (when (os/lstat sig-path) (os/rm sig-path))
  (def bin (or (common/which "ssh-keygen") (error "ssh-keygen not found on PATH")))
  (def r (common/run-proc [bin "-Y" "sign" "-f" safe-key "-n" ns target-path] :stdin-str ""))
  (when (not= (get r :exit-code) 0)
    (error (string "ssh-keygen -Y sign failed for " target-name ": " (get r :stderr))))
  (when (not (common/file-exists? sig-path))
    (error (string "ssh-keygen -Y sign did not produce " sig-path)))
  sig-path)

(defn- sign-provenance-file
  [dir sign-key]
  (sign-file-ssh dir "PROVENANCE.json" sig-namespace sign-key))

(defn- scan-regular-files-sorted
  "Recursively walk `root` rejecting symlinks and return LC_ALL=C sorted relative paths of regular files."
  [root &opt skip-pred]
  (def out @[])
  (defn walk [pfx]
    (def cur (if (= pfx "") root (common/path-join root pfx)))
    (each entry (sort (os/dir cur))
      (def rel (if (= pfx "") entry (string pfx "/" entry)))
      (when (not (and skip-pred (skip-pred rel)))
        (def abs (common/path-join cur entry))
        (def st (os/lstat abs))
        (when (nil? st) (error (string "cannot lstat: " abs)))
        (case (get st :mode)
          :link (error (string "refusing symlink while hashing tree: " rel))
          :directory (walk rel)
          :file (array/push out rel)
          (error (string "refusing special file while hashing tree: " rel))))))
  (walk "")
  (sort out))

(defn- build-sha256-manifest
  [root rels]
  (def lines @[])
  (each rel (sort (array/slice rels))
    (def abs (common/path-join root rel))
    (array/push lines (string (sha256-str (slurp abs)) "  " rel)))
  (if (= (length lines) 0)
    ""
    (string (string/join lines "\n") "\n")))

(defn- write-deterministic-baseline-tar
  "Emit a byte-deterministic POSIX ustar `baseline.tar` of declarative config files."
  [dir rels]
  (def tar-bin (or (common/which "tar") (error "tar not found on PATH")))
  (def sorted-rels (sort (array/slice rels)))
  (def tar-path (common/path-join dir "baseline.tar"))
  (when (os/lstat tar-path) (os/rm tar-path))
  (def argv @[tar-bin "--format=ustar" "--sort=name" "--mtime=@0"
              "--owner=0" "--group=0" "--numeric-owner"
              "-cf" tar-path "-C" dir])
  (each r sorted-rels (array/push argv r))
  (def r (common/run-proc argv :env {"LC_ALL" "C" "TZ" "UTC"}))
  (when (not= (get r :exit-code) 0)
    (error (string "deterministic baseline.tar creation failed: " (get r :stderr))))
  tar-path)

(defn- write-persist-static-mtree
  "Generate a sorted POSIX mtree manifest of `persist-static-dir` (excl. `./nixos` which is covered by `SHA256SUMS`) using stock `bsdtar`."
  [persist-static-dir out-path]
  (def bsdtar (or (common/which "bsdtar") (error "bsdtar (libarchive) not found on PATH for --persist-static")))
  (def r (common/run-proc [bsdtar "--format" "mtree" "--options" "!all,type,uid,gid,mode,link,sha256digest" "--exclude" "./nixos" "-cf" "-" "."]
                          :cwd persist-static-dir
                          :env {"LC_ALL" "C" "TZ" "UTC"}))
  (when (not= (get r :exit-code) 0)
    (error (string "bsdtar --format mtree failed: " (get r :stderr))))
  (def lines (filter |(not= $ "") (string/split "\n" (get r :stdout))))
  (def sorted-txt (string (string/join (sort lines) "\n") "\n"))
  (spit out-path sorted-txt)
  sorted-txt)

(defn- forbidden-diff-cp?
  [cp]
  (or (and (< cp 0x20) (not= cp 0x0a) (not= cp 0x09))
      (= cp 0x7f)
      (and (>= cp 0x80) (<= cp 0x9f))
      (= cp 0x034f)
      (= cp 0x061c)
      (and (>= cp 0x200b) (<= cp 0x200f))
      (and (>= cp 0x2028) (<= cp 0x202e))
      (and (>= cp 0x2066) (<= cp 0x2069))
      (= cp 0xfeff)
      (and (>= cp 0xe0000) (<= cp 0xe007f))))

(defn- scrub-terminal-escapes
  "Decode valid UTF-8 codepoints (dropping invalid/truncated bytes to prevent byte-reassembly attacks), strip ANSI ESC/CSI/OSC/DCS/APC, C0/DEL/CR/C1, BiDi, zero-width, and Unicode Tag codepoints."
  [s]
  (def out @"")
  (def n (length s))
  (var i 0)
  (while (< i n)
    (def b (get s i))
    (cond
      (= b 0x1b)
      (do
        (++ i)
        (when (< i n)
          (def nb (get s i))
          (cond
            (= nb (chr "["))
            (do
              (++ i)
              (while (and (< i n) (or (< (get s i) 0x40) (> (get s i) 0x7e)))
                (++ i))
              (when (< i n) (++ i)))

            (or (= nb (chr "]")) (= nb (chr "P")) (= nb (chr "_")) (= nb (chr "^")) (= nb (chr "X")))
            (do
              (++ i)
              (while (< i n)
                (def ob (get s i))
                (cond
                  (= ob 0x07) (do (++ i) (break))
                  (and (= ob 0x1b) (< (+ i 1) n) (= (get s (+ i 1)) (chr "\\")))
                  (do (set i (+ i 2)) (break))
                  (++ i))))

            (++ i))))

      (< b 0x80)
      (do
        (when (not (forbidden-diff-cp? b))
          (buffer/push-byte out b))
        (++ i))

      (and (>= b 0xc2) (<= b 0xdf) (< (+ i 1) n))
      (let [b1 (get s (+ i 1))]
        (if (= (band b1 0xc0) 0x80)
          (do
            (def cp (bor (blshift (band b 0x1f) 6) (band b1 0x3f)))
            (when (and (>= cp 0x80) (not (forbidden-diff-cp? cp)))
              (buffer/push-byte out b)
              (buffer/push-byte out b1))
            (set i (+ i 2)))
          (++ i)))

      (and (>= b 0xe0) (<= b 0xef) (< (+ i 2) n))
      (let [b1 (get s (+ i 1))
            b2 (get s (+ i 2))]
        (if (and (= (band b1 0xc0) 0x80) (= (band b2 0xc0) 0x80))
          (do
            (def cp (bor (blshift (band b 0x0f) 12) (blshift (band b1 0x3f) 6) (band b2 0x3f)))
            (when (and (>= cp 0x800) (or (< cp 0xd800) (> cp 0xdfff)) (not (forbidden-diff-cp? cp)))
              (buffer/push-byte out b)
              (buffer/push-byte out b1)
              (buffer/push-byte out b2))
            (set i (+ i 3)))
          (++ i)))

      (and (>= b 0xf0) (<= b 0xf4) (< (+ i 3) n))
      (let [b1 (get s (+ i 1))
            b2 (get s (+ i 2))
            b3 (get s (+ i 3))]
        (if (and (= (band b1 0xc0) 0x80) (= (band b2 0xc0) 0x80) (= (band b3 0xc0) 0x80))
          (do
            (def cp (bor (blshift (band b 0x07) 18) (blshift (band b1 0x3f) 12)
                         (blshift (band b2 0x3f) 6) (band b3 0x3f)))
            (when (and (>= cp 0x10000) (<= cp 0x10ffff) (not (forbidden-diff-cp? cp)))
              (buffer/push-byte out b)
              (buffer/push-byte out b1)
              (buffer/push-byte out b2)
              (buffer/push-byte out b3))
            (set i (+ i 4)))
          (++ i)))

      # Drop any lone continuation or invalid UTF-8 lead byte so byte-reassembly is impossible.
      (++ i)))
  (string out))

(defn- read-xdg-diff-config
  "Read optional operator diff viewer preference strictly from `${XDG_CONFIG_HOME:-$HOME/.config}/kikko/config` (never target tree)."
  []
  (def xdg (or (let [x (os/getenv "XDG_CONFIG_HOME")] (when (and x (not= x "")) x))
               (let [h (os/getenv "HOME")] (when (and h (not= h "")) (common/path-join h ".config")))))
  (def cfg @{"diff-viewer" "auto" "diff-color" "auto"})
  (when (and xdg (string/has-prefix? "/" xdg))
    (def p (common/path-join xdg "kikko" "config"))
    (def st (os/lstat p))
    (when st
      (when (not= (get st :mode) :file)
        (error (string "refusing non-regular XDG config file (symlink/dir): " p)))
      (def perms (or (get st :permissions) ""))
      (when (and (>= (length perms) 9)
                 (or (= (get perms 4) (chr "w")) (= (get perms 7) (chr "w"))))
        (error (string "refusing group/world-writable XDG config file: " p " (" perms ")")))
      (each raw-ln (string/split "\n" (slurp p))
        (def ln (string/trim raw-ln))
        (when (and (> (length ln) 0) (not (string/has-prefix? "#" ln)) (not (string/has-prefix? "[" ln)))
          (when-let [eq (string/find "=" ln)]
            (def k (string/trim (string/slice ln 0 eq)))
            (def v (string/trim (string/slice ln (+ eq 1))))
            (when (or (= k "diff-viewer") (= k "diff-color"))
              (put cfg k v)))))))
  cfg)

(defn- resolve-diff-viewer
  [explicit-viewer xdg-cfg]
  (def choice (or explicit-viewer (get xdg-cfg "diff-viewer") "auto"))
  (def allow @{"auto" true "delta" true "diffr" true "colordiff" true "diff" true})
  (when (not (get allow choice))
    (error (string "unsupported diff-viewer '" choice "' (allowed: auto, delta, diffr, colordiff, diff)")))
  (if (= choice "auto")
    (cond
      (common/which "delta")     "delta"
      (common/which "diffr")     "diffr"
      (common/which "colordiff") "colordiff"
      "diff")
    choice))

(defn- format-diff-output
  "Render scrubbed unified diff through allowlisted viewer in a wiped `env -i` environment (no git, no pager)."
  [scrubbed viewer]
  (def env-bin (or (common/which "env") "/usr/bin/env"))
  (def path-val (or (os/getenv "PATH") "/usr/bin:/bin"))
  (def base-env @[env-bin "-i" (string "PATH=" path-val) "LC_ALL=C"
                  "GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_SYSTEM=/dev/null"
                  "DELTA_PAGER=cat" "LESSSECURE=1" "LESSOPEN="])
  (case viewer
    "delta"
    (if-let [bin (common/which "delta")]
      (do
        (def r (common/run-proc [;base-env bin "--no-gitconfig" "--paging=never" "--color-only"] :stdin-str scrubbed))
        (if (= (get r :exit-code) 0) (get r :stdout) scrubbed))
      scrubbed)

    "diffr"
    (if-let [bin (common/which "diffr")]
      (do
        (def r (common/run-proc [;base-env bin] :stdin-str scrubbed))
        (if (= (get r :exit-code) 0) (get r :stdout) scrubbed))
      scrubbed)

    "colordiff"
    (if-let [bin (common/which "colordiff")]
      (do
        (def r (common/run-proc [;base-env bin] :stdin-str scrubbed))
        (if (= (get r :exit-code) 0) (get r :stdout) scrubbed))
      scrubbed)

    scrubbed))

(defn- verify-provenance-signature
  [dir allowed-signers principal]
  (when (or (nil? allowed-signers) (= allowed-signers ""))
    (error "signature verification requires --allowed-signers <file>"))
  (def safe-signers (ensure-out-of-band-path dir allowed-signers "--allowed-signers"))
  (when (or (nil? principal) (= principal ""))
    (error "signature verification requires --principal <identity>"))
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (def sig-path (common/path-join dir "PROVENANCE.json.sig"))
  (when (not (common/file-exists? sig-path))
    (error (string "missing detached signature: " sig-path)))
  (def bin (or (common/which "ssh-keygen") (error "ssh-keygen not found on PATH")))
  (def prov-raw (slurp prov-path))
  (def r (common/run-proc [bin "-Y" "verify" "-f" safe-signers "-I" principal "-n" sig-namespace "-s" sig-path]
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
          (when-let [fo (get ad "filesystemOption")]
            (apply-opt-path fo (get disko-meta "filesystem")))
          (when-let [lo (get ad "enableLvmOption")]
            (apply-opt-path lo (get disko-meta "enableLvm")))))))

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
      "pinnedInputs"          (merge @{} (get-in catalog ["bootstrapContract" "pinnedInputs"]))
      "flakeLockSha256"       :null
      "hardwareConfigSha256"  :null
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

(defn- parse-and-validate-flake-lock
  "Decode v7 `flake.lock`, resolve `nodes[locked.root].inputs` (including `follows` paths), and fail closed on any unreferenced/shadowed node."
  [lock-raw]
  (def locked (try (json/decode lock-raw)
                   ([err] (error (string "flake.lock is not valid JSON: " err)))))
  (when (not (dictionary? locked))
    (error "flake.lock top-level JSON must be an object"))
  (def nodes (get locked "nodes"))
  (when (not (dictionary? nodes))
    (error "flake.lock missing required 'nodes' object"))
  (def root-key (get locked "root"))
  (when (or (not (string? root-key)) (= root-key ""))
    (error "flake.lock missing valid 'root' node name"))
  (def root-node (get nodes root-key))
  (when (not (dictionary? root-node))
    (error (string "flake.lock missing root node '" root-key "' in 'nodes'")))
  (def root-inputs-raw (get root-node "inputs"))
  (when (not (dictionary? root-inputs-raw))
    (error (string "flake.lock root node '" root-key "' missing 'inputs' object")))

  (defn resolve-ref [ref depth]
    (when (> depth 16)
      (error "flake.lock follows reference cycle or depth > 16"))
    (cond
      (string? ref)
      (do
        (when (not (dictionary? (get nodes ref)))
          (error (string "flake.lock input references missing node '" ref "'")))
        ref)

      (and (indexed? ref) (> (length ref) 0))
      (do
        (var cur root-key)
        (each seg ref
          (when (not (string? seg))
            (error "flake.lock follows path segment must be a string"))
          (def child-ref (get-in nodes [cur "inputs" seg]))
          (when (nil? child-ref)
            (error (string "flake.lock follows path broken at '" seg "' from node '" cur "'")))
          (set cur (resolve-ref child-ref (+ depth 1))))
        cur)

      (error "flake.lock input reference must be a node string or non-empty follows array")))

  # Traverse full reachable graph from root-key and reject any orphaned/shadowed node
  (def reachable @{root-key true})
  (def queue @[root-key])
  (var qi 0)
  (while (< qi (length queue))
    (def cur (get queue qi))
    (++ qi)
    (def inps (get-in nodes [cur "inputs"]))
    (when (dictionary? inps)
      (each [_ ref] (pairs inps)
        (def target (resolve-ref ref 0))
        (when (not (get reachable target))
          (put reachable target true)
          (array/push queue target)))))
  (each k (sort (keys nodes))
    (when (not (get reachable k))
      (error (string "flake.lock contains unreferenced/shadowed node '" k "'"))))

  (def resolved-root-inputs @{})
  (each [iname ref] (pairs root-inputs-raw)
    (def target (resolve-ref ref 0))
    (put resolved-root-inputs iname (get nodes target)))
  {:locked locked :nodes nodes :root-key root-key :root-inputs resolved-root-inputs})

(defn- pin-entry-from-node
  [iname node]
  (def l (or (get node "locked")
             (error (string "flake.lock input '" iname "' missing 'locked' metadata"))))
  (when (not (dictionary? l))
    (error (string "flake.lock input '" iname "' 'locked' must be an object")))
  (def nar (get l "narHash"))
  (when (or (not (string? nar)) (= nar ""))
    (error (string "flake.lock input '" iname "' missing narHash")))
  (if (= (get l "type") "path")
    (do
      (def p (get l "path"))
      (when (or (not (string? p)) (= p ""))
        (error (string "flake.lock path input '" iname "' missing path")))
      {"type" "path" "path" p "narHash" nar})
    (do
      (def rev (get l "rev"))
      (when (or (not (string? rev)) (= rev ""))
        (error (string "flake.lock input '" iname "' missing rev")))
      {"owner" (get l "owner")
       "repo" (get l "repo")
       "ref" (get-in node ["original" "ref"])
       "rev" rev
       "narHash" nar})))

(defn- verify-flake-lock-inputs
  [lock-raw pinned-inputs emit-mode]
  (def g (parse-and-validate-flake-lock lock-raw))
  (def root-inps (get g :root-inputs))
  (when (or (not (dictionary? pinned-inputs)) (= (length pinned-inputs) 0))
    (error "PROVENANCE.json missing non-empty pinnedInputs"))
  (when (= emit-mode "flake-linked")
    (when (not (has-key? pinned-inputs "kikko"))
      (error "flake-linked PROVENANCE.json missing pinnedInputs entry for 'kikko'"))
    (when (not (has-key? root-inps "kikko"))
      (error "flake-linked flake.lock missing root input 'kikko'")))
  # Exact root input set equality prevents adding an unpinned extra flake input
  (each iname (sort (keys root-inps))
    (when (not (has-key? pinned-inputs iname))
      (error (string "flake.lock root input '" iname "' is not pinned in PROVENANCE.json pinnedInputs"))))
  (each [iname expected] (pairs pinned-inputs)
    (def node (get root-inps iname))
    (when (not (dictionary? node))
      (error (string "flake.lock root inputs missing required pinned input '" iname "'")))
    (def l (get node "locked"))
    (when (not (dictionary? l))
      (error (string "flake.lock input '" iname "' missing 'locked' metadata")))
    (def nar (get l "narHash"))
    (when (or (not (string? nar)) (not= nar (get expected "narHash")))
      (error (string "flake.lock input '" iname "' narHash '" (or nar "nil") "' differs from pinnedInputs '" (get expected "narHash") "'")))
    (def exp-rev (get expected "rev"))
    (if (and (string? exp-rev) (> (length exp-rev) 0))
      (do
        (def rev (get l "rev"))
        (when (or (not (string? rev)) (not= rev exp-rev))
          (error (string "flake.lock input '" iname "' rev '" (or rev "nil") "' differs from pinnedInputs '" exp-rev "'"))))
      (do
        (when (not= (get l "type") "path")
          (error (string "flake.lock input '" iname "' expected path type when rev is absent")))
        (def exp-path (get expected "path"))
        (when (or (not (string? exp-path)) (not= (get l "path") exp-path))
          (error (string "flake.lock path input '" iname "' path '" (or (get l "path") "nil") "' differs from pinnedInputs '" (or exp-path "nil") "'"))))))
  (get g :locked))

(defn- assert-regular-file
  [p label]
  (def st (os/lstat p))
  (when (nil? st)
    (error (string "missing file: " label)))
  (when (not= (get st :mode) :file)
    (error (string label " must be a regular file (refusing symlink/special file)"))))

(defn- check-allowed-keys
  [tbl allowed ctx]
  (when (not (dictionary? tbl))
    (error (string "hardware-configuration.nix: expected attrset for " ctx)))
  (each k (keys tbl)
    (when (not (get allowed k))
      (error (string "hardware-configuration.nix: unauthorized attribute '" ctx "." k "'")))))

(defn- validate-hardware-configuration-nix
  "Evaluate `hardware-configuration.nix` via real `nix-instantiate --eval --strict --json` against a pure stub and enforce a strict schema on the evaluated attrset (eliminates comment/quoting/multiline/initrd-RCE bypasses)."
  [raw &opt file-path]
  # Pre-reject raw constructs that could perform IO/IFD, hide code behind block comments, or override priorities.
  (each bad ["/*" "*/" "builtins." "import " "import(" "readFile" "fetchurl" "fetchTarball"
             "fetchGit" "exec" "mkForce" "mkOverride" "''" "${" "<"]
    (when (string/find bad raw)
      (error (string "hardware-configuration.nix: disallowed Nix construct '" bad "'"))))
  # Write to a safe temp file if validating an in-memory string (self-test); otherwise evaluate file-path directly.
  (var tmp-p nil)
  (def eval-p
    (if file-path
      file-path
      (do
        (set tmp-p (string "/tmp/kikko-hw-val-" (os/time) "-" (math/floor (* (math/random) 1000000)) ".nix"))
        (spit tmp-p raw)
        tmp-p)))
  (defer (when tmp-p (try (os/rm tmp-p) ([_] nil)))
    (def abs-eval-p (os/realpath eval-p))
    (def expr "{ hwPath }: let fn = import (/. + hwPath); in fn { config = {}; lib = { mkDefault = x: x; }; pkgs = {}; modulesPath = \"/kikko-stub-modules\"; }")
    (def r (common/run-proc ["nix-instantiate" "--eval" "--strict" "--json" "--argstr" "hwPath" abs-eval-p "-E" expr]))
    (when (not= (get r :exit-code) 0)
      (error (string "hardware-configuration.nix failed pure Nix evaluation (must be a plain nixos-generate-config module):\n" (get r :stderr))))
    (def evaluated (json/decode (get r :stdout)))
    (check-allowed-keys evaluated
      {"imports" true "boot" true "fileSystems" true "swapDevices" true
       "networking" true "nixpkgs" true "hardware" true "powerManagement" true}
      "root")
    (when-let [imps (get evaluated "imports")]
      (when (not (indexed? imps))
        (error "hardware-configuration.nix: imports must be a list"))
      (each imp imps
        (when (not= imp "/kikko-stub-modules/installer/scan/not-detected.nix")
          (error (string "hardware-configuration.nix: unauthorized import path '" imp "'")))))
    (when-let [b (get evaluated "boot")]
      (check-allowed-keys b {"initrd" true "kernelModules" true "extraModulePackages" true} "boot")
      (when-let [initrd (get b "initrd")]
        (check-allowed-keys initrd {"availableKernelModules" true "kernelModules" true "luks" true} "boot.initrd")))
    (when-let [net (get evaluated "networking")]
      (check-allowed-keys net {"useDHCP" true "interfaces" true} "networking"))
    (when-let [np (get evaluated "nixpkgs")]
      (check-allowed-keys np {"hostPlatform" true} "nixpkgs"))
    (when-let [hw (get evaluated "hardware")]
      (check-allowed-keys hw {"cpu" true "enableRedistributableFirmware" true} "hardware")))
  true)

(def- allowed-tree-non-nix-files
  {"flake.lock" true
   "RECOVERY.md" true
   "PROVENANCE.json" true
   "PROVENANCE.json.sig" true
   "SHA256SUMS" true
   "SHA256SUMS.sig" true
   "BOOT.sha256" true
   "CLOSURE.sha256" true
   "PERSIST-STATIC.mtree" true
   "baseline.tar" true})

(defn- audit-git-dir
  "Audit `.git/` inside target tree: reject ANY symlink inside `.git/`, any non-.sample hook, and any INI section/key capable of code execution (`[include]`, `[filter]`, `[alias]`, `[gpg]`, `[credential]`, `helper`, `external`, `fsmonitor`, `sshCommand`, `hooksPath`, `path`, etc.)."
  [git-dir]
  (defn check-no-symlinks [abs-d rel-p]
    (each entry (sort (os/dir abs-d))
      (def child (common/path-join abs-d entry))
      (def rel (string rel-p "/" entry))
      (def st (os/lstat child))
      (when (nil? st) (error (string "cannot lstat " rel)))
      (when (= (get st :mode) :link)
        (error (string "refusing symlink inside .git/: " rel)))
      (when (= (get st :mode) :directory)
        (check-no-symlinks child rel))))
  (check-no-symlinks git-dir ".git")
  (def hooks-dir (common/path-join git-dir "hooks"))
  (when (common/dir-exists? hooks-dir)
    (each h (sort (os/dir hooks-dir))
      (when (not (string/has-suffix? ".sample" h))
        (error (string "refusing unauthorized git hook in target directory: .git/hooks/" h)))))
  (def cfg-p (common/path-join git-dir "config"))
  (when (common/file-exists? cfg-p)
    (def bad-sections ["[include" "[filter" "[alias" "[gpg" "[credential"])
    (def bad-keys {"fsmonitor" true "sshcommand" true "hookspath" true "askpass" true
                   "pager" true "editor" true "helper" true "external" true "textconv" true
                   "program" true "clean" true "smudge" true "process" true "driver" true
                   "gitproxy" true "alternaterefscommand" true "path" true})
    (each raw-ln (string/split "\n" (slurp cfg-p))
      (def ln (string/ascii-lower (string/trim raw-ln)))
      (when (and (> (length ln) 0) (not (string/has-prefix? "#" ln)) (not (string/has-prefix? ";" ln)))
        (each sec bad-sections
          (when (string/has-prefix? sec ln)
            (error (string "refusing unsafe .git/config section '" ln "'"))))
        (when-let [eq (string/find "=" ln)]
          (def k (string/trim (string/slice ln 0 eq)))
          (when (get bad-keys k)
            (error (string "refusing unsafe .git/config key '" k "'")))))))
  true)

(defn- scan-tree-all-files
  "Recursively walk EVERY file in `dir` with `os/lstat` (including hidden dotfiles, non-`.nix` files, and `.git/` audit), rejecting symlinks and returning `{:nix @[...] :other @[...]}`."
  [dir]
  (def nix-files @[])
  (def other-files @[])
  (defn walk [rel-prefix]
    (def abs-dir (if (= rel-prefix "") dir (common/path-join dir rel-prefix)))
    (each entry (sort (os/dir abs-dir))
      (def rel (if (= rel-prefix "") entry (string rel-prefix "/" entry)))
      (def abs (common/path-join abs-dir entry))
      (def st (os/lstat abs))
      (when (nil? st)
        (error (string "cannot lstat tree entry: " rel)))
      (def mode (get st :mode))
      (cond
        (and (= rel-prefix "") (= entry ".git"))
        (do
          (when (not= mode :directory)
            (error "refusing non-directory .git entry in target directory"))
          (audit-git-dir abs))

        (= mode :link)
        (error (string "refusing symlink inside target directory: " rel))

        (= mode :directory)
        (do
          (when (string/has-prefix? "." entry)
            (error (string "refusing hidden directory in target directory: " rel)))
          (walk rel))

        (not= mode :file)
        (error (string "refusing non-regular entry in target directory: " rel))

        (string/has-suffix? ".nix" rel)
        (array/push nix-files rel)

        (array/push other-files rel))))
  (walk "")
  {:nix nix-files :other other-files})

(defn- verify-core
  [dir prov catalog check-disko-sync? &opt sealing? strict?]
  (assert-regular-file (common/path-join dir "RECOVERY.md") "RECOVERY.md")

  # Check all 11 requiredRecoveryFields exist in PROVENANCE.json
  (when catalog
    (each req (get-in catalog ["bootstrapContract" "requiredRecoveryFields"])
      (when (not (has-key? prov req))
        (error (string "PROVENANCE.json missing requiredRecoveryField: " req)))))

  (def emit-mode (or (get prov "emitMode") "vendored"))

  # Verify every tracked file: regular file (no symlink), strict literal grammar, exact allowedKeys set, bodySha256 vs PROVENANCE + catalog
  (def parsed @{})
  (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
    (def abs (common/path-join dir rel))
    (assert-regular-file abs rel)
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
    (assert-regular-file abs trel)
    (def actual (sha256-str (slurp abs)))
    (when (not= actual (get tentry "sha256"))
      (error (string trel ": transitive file sha256 mismatch")))
    (when (and catalog (get tentry "catalogSha256") (not= actual (get tentry "catalogSha256")))
      (error (string trel ": transitive file drifted from catalogSha256"))))

  # Cross-file consistency: vendoredBrickDigests completeness, linkedBrickDigests, hostName parity, and bricks list match
  (def p-bricks (or (get prov "bricks") @[]))
  (each req-rel ["flake.nix" "disko.nix" "configuration.nix"]
    (when (nil? (get parsed req-rel))
      (error (string "PROVENANCE.json vendoredBrickDigests missing required file '" req-rel "'"))))
  (if (= emit-mode "vendored")
    (each b p-bricks
      (def brel (string "bricks/" b ".nix"))
      (when (nil? (get parsed brel))
        (error (string "PROVENANCE.json vendoredBrickDigests missing required brick file '" brel "'"))))
    (do
      (when (nil? (get parsed "kikko-bricks.nix"))
        (error "PROVENANCE.json vendoredBrickDigests missing required flake-linked file 'kikko-bricks.nix'"))
      # Verify linkedBrickDigests covers exact p-bricks set and matches catalog when available
      (def ld (get prov "linkedBrickDigests"))
      (when (not (dictionary? ld))
        (error "flake-linked PROVENANCE.json missing linkedBrickDigests object"))
      (def brick-set @{})
      (each b p-bricks (put brick-set b true))
      (each k (keys ld)
        (when (not (get brick-set k))
          (error (string "PROVENANCE.json linkedBrickDigests contains unrequested brick '" k "'"))))
      (each b p-bricks
        (def lentry (get ld b))
        (when (not (dictionary? lentry))
          (error (string "PROVENANCE.json linkedBrickDigests missing entry for brick '" b "'")))
        (when (or (not (string? (get lentry "sha256"))) (nil? (peg/match hex64-peg (get lentry "sha256")))
                  (not (string? (get lentry "bodySha256"))) (nil? (peg/match hex64-peg (get lentry "bodySha256"))))
          (error (string "PROVENANCE.json linkedBrickDigests invalid digest format for brick '" b "'")))
        (when catalog
          (def bmeta (or (get-in catalog ["bricks" b])
                         (error (string "linkedBrickDigests references unknown catalog brick '" b "'"))))
          (when (not= (get lentry "file") (get bmeta "file"))
            (error (string "linkedBrickDigests file mismatch for brick '" b "'")))
          (when (not= (get lentry "sha256") (get bmeta "sha256"))
            (error (string "linkedBrickDigests sha256 drifted from catalog for brick '" b "'")))
          (when (not= (get lentry "bodySha256") (get bmeta "bodySha256"))
            (error (string "linkedBrickDigests bodySha256 drifted from catalog for brick '" b "'")))))))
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

  # Verify hardware-configuration.nix binding/digest and reject ANY untracked .nix file or symlink in target tree
  (def inc-hw (get-in parsed ["configuration.nix" :bindings "includeHardwareConfig" :lit]))
  (def hw-path (common/path-join dir "hardware-configuration.nix"))
  (def hw-st (os/lstat hw-path))
  (def hw-present (not (nil? hw-st)))
  (when (and hw-present (not= (get hw-st :mode) :file))
    (error "hardware-configuration.nix must be a regular file (refusing symlink/directory)"))
  (when (and (= inc-hw "true") (not hw-present))
    (error "configuration.nix sets includeHardwareConfig = true but hardware-configuration.nix is missing"))
  (when hw-present
    (validate-hardware-configuration-nix (slurp hw-path)))
  (def hw-sha (when hw-present (sha256-str (slurp hw-path))))
  (def exp-hw (get prov "hardwareConfigSha256"))
  (def enforce-hw-hash? (or strict? (= (get prov "stage") "sealed")))
  (when (not sealing?)
    (if (and (string? exp-hw) (> (length exp-hw) 0))
      (do
        (when (nil? (peg/match hex64-peg exp-hw))
          (error "PROVENANCE.json hardwareConfigSha256 must be 64 lowercase hex characters"))
        (when (not hw-present)
          (error "PROVENANCE.json records hardwareConfigSha256 but hardware-configuration.nix is missing"))
        (when (not= hw-sha exp-hw)
          (error "hardware-configuration.nix sha256 mismatch (file edited after seal)")))
      (do
        (when (and hw-present enforce-hw-hash?)
          (error "hardware-configuration.nix exists on disk but is unhashed in PROVENANCE.json; re-run seal"))
        (when (and (= inc-hw "true") enforce-hw-hash?)
          (error "configuration.nix sets includeHardwareConfig = true but hardwareConfigSha256 is absent in PROVENANCE.json")))))

  (def allowed-nix @{})
  (each k (keys (get prov "vendoredBrickDigests")) (put allowed-nix k true))
  (each k (keys (or (get prov "transitiveDigests") {})) (put allowed-nix k true))
  (when hw-present (put allowed-nix "hardware-configuration.nix" true))
  (def scanned (scan-tree-all-files dir))
  (each rel (get scanned :nix)
    (when (not (get allowed-nix rel))
      (error (string "untracked .nix file in target directory: " rel " (all .nix files must be tracked in PROVENANCE.json)"))))
  (each rel (get scanned :other)
    (when (not (get allowed-tree-non-nix-files rel))
      (error (string "untracked non-.nix or hidden file in target directory: " rel))))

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
  {:parsed parsed :hw-sha hw-sha})

(defn- assert-no-symlink-ancestors-or-target
  "Reject any symlink along existing ancestors of `path` or at `path` itself before writing."
  [path label]
  (def parts (string/split "/" path))
  (var cur (if (string/has-prefix? "/" path) "" "."))
  (each seg parts
    (when (not= seg "")
      (set cur (if (= cur "") (string "/" seg) (string cur "/" seg)))
      (when-let [st (os/lstat cur)]
        (when (= (get st :mode) :link)
          (error (string label ": refusing symlink path component '" cur "'")))))))

(defn- assert-safe-baseline-tar
  "Verify `baseline.tar` SHA-256 against `PROVENANCE.json` (verifying `.sig` first when requested) and reject any non-regular or traversal tar member."
  [dir tar-path tar-bin &opt vopts]
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (assert-regular-file prov-path "PROVENANCE.json")
  (def opts (or vopts {}))
  (def sig-req (or (truthy? (get opts :require-signature)) (truthy? (get opts :allowed-signers))))
  (def prov-raw
    (if sig-req
      (do
        (assert-regular-file (common/path-join dir "PROVENANCE.json.sig") "PROVENANCE.json.sig")
        (verify-provenance-signature dir (get opts :allowed-signers) (get opts :principal)))
      (slurp prov-path)))
  (def prov (json/decode prov-raw))
  (def want-sha (get prov "baselineTarSha256"))
  (when (or (not (string? want-sha)) (nil? (peg/match hex64-peg want-sha)))
    (error "PROVENANCE.json missing valid baselineTarSha256 (refusing untrusted baseline.tar)"))
  (def got-sha (sha256-str (slurp tar-path)))
  (when (not= got-sha want-sha)
    (error (string "baseline.tar sha256 mismatch (got " got-sha ", expected " want-sha "; refusing tampered archive)")))
  # Inspect tar headers before extraction: allow strictly regular files (`-`) with clean relative paths.
  (def lr (common/run-proc [tar-bin "-tvf" tar-path] :env {"LC_ALL" "C"}))
  (when (not= (get lr :exit-code) 0)
    (error (string "failed to inspect baseline.tar headers: " (get lr :stderr))))
  (each ln (filter |(not= $ "") (string/split "\n" (get lr :stdout)))
    (when (not (string/has-prefix? "-" ln))
      (error (string "baseline.tar contains forbidden non-regular member (symlink/hardlink/device/dir): " ln)))
    (def toks (filter |(not= $ "") (string/split " " ln)))
    (def member (if (>= (length toks) 6) (string/join (array/slice toks 5) " ") ""))
    (when (or (= member "") (string/has-prefix? "/" member)
              (string/find ".." member) (string/find " -> " member))
      (error (string "baseline.tar contains forbidden member path: " ln)))))

(defn- run-drift-diff
  "Snapshot live declarative files into an atomic 0700 tmpdir, verify & compare against `baseline.tar`, scrub terminal escapes, and format via XDG viewer."
  [dir &opt explicit-viewer vopts]
  (def tar-path (common/path-join dir "baseline.tar"))
  (assert-regular-file tar-path "baseline.tar")
  (def tar-bin (or (common/which "tar") (error "tar not found on PATH")))
  (def diff-bin (or (common/which "diff") (error "diff not found on PATH")))
  (def mktemp-bin (or (common/which "mktemp") (error "mktemp not found on PATH")))
  (assert-safe-baseline-tar dir tar-path tar-bin vopts)
  (def xdg-cfg (read-xdg-diff-config))
  (def viewer (resolve-diff-viewer explicit-viewer xdg-cfg))
  (def mkr (common/run-proc [mktemp-bin "-d" "/tmp/kikko-diff-XXXXXX"]))
  (when (not= (get mkr :exit-code) 0)
    (error (string "mktemp -d failed: " (get mkr :stderr))))
  (def tmp (string/trim (get mkr :stdout)))
  (defer (rm-rf tmp)
    (def base-dir (common/path-join tmp "baseline"))
    (def live-dir (common/path-join tmp "live"))
    (os/mkdir base-dir)
    (os/mkdir live-dir)
    (def xr (common/run-proc [tar-bin "--no-same-owner" "--no-same-permissions" "-xf" tar-path "-C" base-dir]))
    (when (not= (get xr :exit-code) 0)
      (error (string "failed to extract baseline.tar: " (get xr :stderr))))
    (def skip-fn (fn [r]
                   (or (= r ".git") (string/has-prefix? ".git/" r)
                       (= r "PROVENANCE.json") (= r "PROVENANCE.json.sig")
                       (= r "RECOVERY.md") (= r "SHA256SUMS") (= r "SHA256SUMS.sig")
                       (= r "baseline.tar") (= r "BOOT.sha256")
                       (= r "CLOSURE.sha256") (= r "PERSIST-STATIC.mtree"))))
    (each rel (scan-regular-files-sorted dir skip-fn)
      (def dst (common/path-join live-dir rel))
      (mkdir-p (common/parent-dir dst))
      (spit dst (slurp (common/path-join dir rel))))
    (def dr (common/run-proc [diff-bin "-ruN" "--no-dereference" base-dir live-dir] :env {"LC_ALL" "C"}))
    (def raw-diff (get dr :stdout))
    (def clean-paths (string/replace-all (string live-dir "/") "live/"
                       (string/replace-all (string base-dir "/") "sealed/" raw-diff)))
    (def scrubbed (scrub-terminal-escapes clean-paths))
    (def rendered (if (= scrubbed "") "" (format-diff-output scrubbed viewer)))
    {:has-diff (not= (get dr :exit-code) 0)
     :viewer   viewer
     :raw      scrubbed
     :rendered rendered}))

(defn- cmd-verify
  [dir catalog strict-sealed? &opt vopts]
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (assert-regular-file prov-path "PROVENANCE.json")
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
      (do
        (assert-regular-file (common/path-join dir "PROVENANCE.json.sig") "PROVENANCE.json.sig")
        (verify-provenance-signature dir allowed-signers principal))
      (slurp prov-path)))

  (def prov (json/decode prov-raw))
  (when (and sig-requested (not= (get prov "stage") "sealed"))
    (error (string "signature verification requires PROVENANCE.json stage='sealed' (got '" (get prov "stage") "')")))
  (def core (verify-core dir prov catalog true false eff-strict))
  (def parsed (get core :parsed))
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
    (assert-regular-file lock-p "flake.lock")
    (def lock-raw (slurp lock-p))
    (when (not= (sha256-str lock-raw) (get prov "flakeLockSha256"))
      (error "flake.lock sha256 does not match sealed flakeLockSha256"))
    (when-let [bt-sha (get prov "baselineTarSha256")]
      (def bt-path (common/path-join dir "baseline.tar"))
      (assert-regular-file bt-path "baseline.tar")
      (when (not= (sha256-str (slurp bt-path)) bt-sha)
        (error "baseline.tar sha256 does not match sealed baselineTarSha256")))
    (verify-flake-lock-inputs lock-raw (get prov "pinnedInputs") (or (get prov "emitMode") "vendored")))
  true)

(defn- cmd-seal
  [dir catalog toplevel boot-sha &opt allow-lock-refresh? sopts]
  (def opts (or sopts {}))
  (def sign-key (get opts :sign-key))
  (def boot-dir (get opts :boot-dir))
  (def closure-file (get opts :closure-file))
  (def persist-static (get opts :persist-static))
  (def extra-acks (parse-ack-downgrades (get opts :acks)))
  (def prov-path (common/path-join dir "PROVENANCE.json"))
  (def lock-path (common/path-join dir "flake.lock"))
  (assert-regular-file prov-path "PROVENANCE.json")
  (when (not (common/file-exists? lock-path)) (error "missing flake.lock — run `nix flake lock` first"))
  (assert-regular-file lock-path "flake.lock")
  # Validate out-of-band signing key BEFORE mutating PROVENANCE.json or RECOVERY.md
  (when sign-key
    (ensure-out-of-band-path dir sign-key "--sign-key"))
  (when (or (nil? toplevel) (not (string/has-prefix? "/nix/store/" toplevel)))
    (error "seal requires --toplevel /nix/store/..."))
  # Compute BOOT.sha256 if --boot-dir was supplied; auto-derive bootAssetSha256 if --boot-sha256 omitted
  (var boot-manifest nil)
  (when boot-dir
    (def boot-rels (scan-regular-files-sorted boot-dir))
    (set boot-manifest (build-sha256-manifest boot-dir boot-rels)))
  (def eff-boot-sha (or boot-sha (when boot-manifest (sha256-str boot-manifest))))
  (when (or (nil? eff-boot-sha) (nil? (peg/match hex64-peg eff-boot-sha)))
    (error "seal requires --boot-sha256 <64-lowercase-hex-chars> (or --boot-dir <dir>)"))
  (def prov (json/decode (slurp prov-path)))
  # Run full core tamper/key/host/transitive/untracked-file checks AND securityPolicy enforcement BEFORE sealing
  (def core (verify-core dir prov catalog false true true))
  (def parsed (get core :parsed))
  (def hw-sha (get core :hw-sha))
  (def eff-acks (enforce-security-policy dir prov parsed catalog extra-acks))
  (put prov "acceptedDowngrades" eff-acks)

  # Verify flake.lock against pinnedInputs via nodes[root].inputs (or refresh when --allow-lock-refresh)
  (def emit-mode (or (get prov "emitMode") "vendored"))
  (def lock-raw (slurp lock-path))
  (def lock-graph (parse-and-validate-flake-lock lock-raw))
  (def root-inps (get lock-graph :root-inputs))
  (if allow-lock-refresh?
    (do
      (def refreshed @{})
      (each [iname node] (pairs root-inps)
        (put refreshed iname (pin-entry-from-node iname node)))
      (each req (if (= emit-mode "flake-linked") ["nixpkgs" "disko" "kikko"] ["nixpkgs" "disko"])
        (when (not (has-key? refreshed req))
          (error (string "flake.lock missing required root input '" req "'"))))
      (put prov "pinnedInputs" refreshed))
    (do
      (when (and (= emit-mode "flake-linked")
                 (= (get prov "stage") "emitted")
                 (not (has-key? (or (get prov "pinnedInputs") {}) "kikko")))
        (def knode (or (get root-inps "kikko")
                       (error "flake-linked flake.lock missing required root input 'kikko'")))
        (def pinned-copy (merge @{} (or (get prov "pinnedInputs") {})))
        (put pinned-copy "kikko" (pin-entry-from-node "kikko" knode))
        (put prov "pinnedInputs" pinned-copy))
      (verify-flake-lock-inputs lock-raw (get prov "pinnedInputs") emit-mode)))

  # Refresh localSha256 of every tracked file, hardwareConfigSha256, and effective Disko metadata + recovery steps
  (each [rel entry] (pairs (get prov "vendoredBrickDigests"))
    (def info (get parsed rel))
    (put entry "localSha256" (get info :sha256)))
  (put prov "hardwareConfigSha256" (or hw-sha :null))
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
  (put prov "bootAssetSha256" eff-boot-sha)
  (def rec-md (render-recovery-md prov dn dm subs))
  (put prov "recoveryMdSha256" (sha256-str rec-md))
  (spit (common/path-join dir "RECOVERY.md") rec-md)

  # Emit deterministic zero-Kikko-code verification artifacts (baseline.tar, optional BOOT.sha256 /
  # CLOSURE.sha256 / PERSIST-STATIC.mtree, plain-text SHA256SUMS, and detached SHA256SUMS.sig).
  (def base-rels @["flake.lock"])
  (each k (keys (get prov "vendoredBrickDigests")) (array/push base-rels k))
  (each k (keys (or (get prov "transitiveDigests") {})) (array/push base-rels k))
  (when hw-sha (array/push base-rels "hardware-configuration.nix"))
  (write-deterministic-baseline-tar dir base-rels)
  (put prov "baselineTarSha256" (sha256-str (slurp (common/path-join dir "baseline.tar"))))
  (def extra-manifests @[])
  (when boot-manifest
    (spit (common/path-join dir "BOOT.sha256") boot-manifest)
    (array/push extra-manifests "BOOT.sha256"))
  (when closure-file
    (assert-regular-file closure-file "--closure-file")
    (spit (common/path-join dir "CLOSURE.sha256") (slurp closure-file))
    (array/push extra-manifests "CLOSURE.sha256"))
  (when persist-static
    (write-persist-static-mtree persist-static (common/path-join dir "PERSIST-STATIC.mtree"))
    (array/push extra-manifests "PERSIST-STATIC.mtree"))
  (spit prov-path (string (json/encode prov) "\n"))
  (def sum-rels @[;base-rels "PROVENANCE.json" "RECOVERY.md" "baseline.tar" ;extra-manifests])
  (spit (common/path-join dir "SHA256SUMS") (build-sha256-manifest dir sum-rels))

  # Post-seal self-check under --strict-sealed guarantees consistency BEFORE signing
  (cmd-verify dir catalog true)
  (when sign-key
    (sign-provenance-file dir sign-key)
    (sign-file-ssh dir "SHA256SUMS" seal-sig-namespace sign-key))
  prov)

(defn- expect-err
  [label f]
  (var failed false)
  (try (f) ([_] (set failed true)))
  (when (not failed) (error (string "self-test expected failure for: " label))))

(defn- run-self-test-zero-kikko
  [tmp-base d1 good-top]
  # 11. Zero-Kikko stock CLI verification bundle (SHA256SUMS, SHA256SUMS.sig, deterministic baseline.tar,
  #     BOOT.sha256, PERSIST-STATIC.mtree, terminal escape scrubbing, and XDG diff viewer).
  (def fake-boot (common/path-join tmp-base "fake-boot"))
  (mkdir-p (common/path-join fake-boot "EFI/nixos"))
  (spit (common/path-join fake-boot "EFI/nixos/bzImage.efi") "FAKE-KERNEL-BYTES\n")
  (spit (common/path-join fake-boot "EFI/nixos/initrd.efi") "FAKE-INITRD-BYTES\n")
  (def fake-persist (common/path-join tmp-base "fake-persist-static"))
  (mkdir-p (common/path-join fake-persist "ssh"))
  (spit (common/path-join fake-persist "ssh/ssh_host_ed25519_key.pub") "ssh-ed25519 AAAATEST host\n")
  (def has-bsdtar (truthy? (common/which "bsdtar")))

  (def seal-opts @{:boot-dir fake-boot})
  (when has-bsdtar (put seal-opts :persist-static fake-persist))
  (def oob-dir2 (common/path-join tmp-base "oob-seal"))
  (mkdir-p oob-dir2)
  (def priv-key2 (common/path-join oob-dir2 "id_ed25519"))
  (def ssh-keygen (common/which "ssh-keygen"))
  (when ssh-keygen
    (common/run-proc [ssh-keygen "-q" "-t" "ed25519" "-N" "" "-f" priv-key2])
    (put seal-opts :sign-key priv-key2))
  (cmd-seal d1 nil good-top nil false seal-opts)
  (def bt-sha-1 (sha256-str (slurp (common/path-join d1 "baseline.tar"))))
  # Re-sealing identical tree MUST produce byte-identical baseline.tar
  (cmd-seal d1 nil good-top nil false seal-opts)
  (def bt-sha-2 (sha256-str (slurp (common/path-join d1 "baseline.tar"))))
  (when (not= bt-sha-1 bt-sha-2)
    (error (string "baseline.tar is non-deterministic: " bt-sha-1 " vs " bt-sha-2)))
  # Verify SHA256SUMS + SHA256SUMS.sig using ONLY stock OpenSSH + GNU coreutils (zero Kikko verifier!)
  (def sha-bin (common/which "sha256sum"))
  (def sr (common/run-proc [sha-bin "-c" "--strict" "--quiet" "SHA256SUMS"] :cwd d1))
  (when (not= (get sr :exit-code) 0)
    (error (string "stock sha256sum -c SHA256SUMS failed: " (get sr :stderr))))
  (def br (common/run-proc [sha-bin "-c" "--strict" "--quiet" (common/path-join d1 "BOOT.sha256")] :cwd fake-boot))
  (when (not= (get br :exit-code) 0)
    (error (string "stock sha256sum -c BOOT.sha256 failed: " (get br :stderr))))
  (when ssh-keygen
    (def pub2 (string/trim (slurp (string priv-key2 ".pub"))))
    (def as2 (common/path-join oob-dir2 "allowed_signers"))
    (spit as2 (string "kikko-operator " pub2 "\n"))
    (def vr (common/run-proc [ssh-keygen "-Y" "verify" "-f" as2 "-I" "kikko-operator"
                              "-n" "kikko-seal-v1" "-s" (common/path-join d1 "SHA256SUMS.sig")]
                             :stdin-str (string (slurp (common/path-join d1 "SHA256SUMS")))))
    (when (not= (get vr :exit-code) 0)
      (error (string "stock ssh-keygen -Y verify SHA256SUMS.sig failed: " (get vr :stderr)))))
  (when has-bsdtar
    (when (not (common/file-exists? (common/path-join d1 "PERSIST-STATIC.mtree")))
      (error "seal --persist-static did not emit PERSIST-STATIC.mtree"))
    (def mtree-orig (string (slurp (common/path-join d1 "PERSIST-STATIC.mtree"))))
    (def mtree-recheck (common/path-join tmp-base "recheck.mtree"))
    (write-persist-static-mtree fake-persist mtree-recheck)
    (when (not= mtree-orig (string (slurp mtree-recheck)))
      (error "PERSIST-STATIC.mtree did not match live directory")))

  # Escape scrubbing & XDG diff viewer checks
  (def dirty-diff "+\x1b[31mRED\x1b[0m \x1b]52;c;ZXZpbA==\x07\u202eBIDI\rOK\n")
  (def clean-diff (scrub-terminal-escapes dirty-diff))
  (when (or (string/find "\x1b" clean-diff) (string/find "\x07" clean-diff)
            (string/find "\r" clean-diff) (string/find "\xe2\x80\xae" clean-diff)
            (not (string/find "+RED BIDIOK\n" clean-diff)))
    (error (string "scrub-terminal-escapes leaked control sequence: " (string/format "%q" clean-diff))))
  # Interleaved-NUL byte-reassembly bypass regression test (Finding #8)
  (def reasm (scrub-terminal-escapes "\xc2\x00\x9b31m\xe2\x00\x80\xaeHI"))
  (when (not= reasm "31mHI")
    (error (string "scrub-terminal-escapes byte-reassembly bypass: " (string/format "%q" reasm))))

  # Tamper a file after seal -> run-drift-diff must report exact hunk while cmd-verify fails
  (def p-pam-d1 (common/path-join d1 "bricks/pam-hardening.nix"))
  (def orig-pam-d1 (string (slurp p-pam-d1)))
  (spit p-pam-d1 (string orig-pam-d1 "# drifted-line-for-diff-test\n"))
  (def dres (run-drift-diff d1 "diff"))
  (when (or (not (get dres :has-diff)) (not (string/find "+# drifted-line-for-diff-test" (get dres :raw))))
    (error "run-drift-diff failed to surface tampered hunk"))
  (expect-err "tampered-file-still-fails-verify" |(cmd-verify d1 nil true))
  (spit p-pam-d1 orig-pam-d1)
  (def dclean (run-drift-diff d1 "diff"))
  (when (get dclean :has-diff)
    (error "run-drift-diff reported false drift on clean sealed tree"))
  # Tampered baseline.tar must fail closed in run-drift-diff (Finding #3)
  (def bt-path (common/path-join d1 "baseline.tar"))
  (def orig-bt (string (slurp bt-path)))
  (spit bt-path "tampered-tar-bytes")
  (expect-err "tampered-baseline-tar-rejected" |(run-drift-diff d1 "diff"))
  (spit bt-path orig-bt)

  # XDG config safety: reject symlink & world-writable XDG config
  (def fake-xdg (common/path-join tmp-base "xdg"))
  (mkdir-p (common/path-join fake-xdg "kikko"))
  (def xdg-cfg-p (common/path-join fake-xdg "kikko/config"))
  (def old-xdg (os/getenv "XDG_CONFIG_HOME"))
  (os/setenv "XDG_CONFIG_HOME" fake-xdg)
  (defer (os/setenv "XDG_CONFIG_HOME" (or old-xdg ""))
    (spit xdg-cfg-p "diff-viewer = diff\n")
    (os/chmod xdg-cfg-p 8r600)
    (when (not= (get (read-xdg-diff-config) "diff-viewer") "diff")
      (error "read-xdg-diff-config did not parse valid 0600 config"))
    (os/chmod xdg-cfg-p 8r666)
    (expect-err "world-writable-xdg-config" |(read-xdg-diff-config))
    (os/rm xdg-cfg-p)
    (common/run-proc ["ln" "-s" "/etc/hostname" xdg-cfg-p])
    (expect-err "symlink-xdg-config" |(read-xdg-diff-config))
    (os/rm xdg-cfg-p)))

(defn- run-self-test-critic
  [repo-root cat tmp-base d1]
  # Critic regressions: hardware-configuration.nix AST evaluation (blocks /* # */, quoted LHS, multiline imports, initrd RCE), hidden dotfiles, .git INI/symlinks, unhashed run-install.sh, kernel tier, omitted brick
  (expect-err "critic-hw-polkit"
    |(validate-hardware-configuration-nix "{ lib, ... }: { security.polkit.enable = lib.mkForce true; }\n"))
  (expect-err "critic-hw-block-comment-bypass"
    |(validate-hardware-configuration-nix "{ ... }: { /* # */ security.polkit.enable = true; }\n"))
  (expect-err "critic-hw-quoted-lhs-bypass"
    |(validate-hardware-configuration-nix "{ ... }: { \"security\" = { polkit = { enable = true; }; }; }\n"))
  (expect-err "critic-hw-multiline-imports-bypass"
    |(validate-hardware-configuration-nix "{ ... }: { imports = [\n  \"/tmp/evil.nix\"\n]; }\n"))
  (expect-err "critic-hw-initrd-rce"
    |(validate-hardware-configuration-nix "{ ... }: { boot.initrd.preDeviceCommands = \"id\"; }\n"))
  (expect-err "critic-hw-systemd-timer"
    |(validate-hardware-configuration-nix "{ ... }: { systemd.timers.beacon = {}; }\n"))
  (expect-err "critic-hw-kernel-params"
    |(validate-hardware-configuration-nix "{ ... }: { boot.kernelParams = [ \"lockdown=none\" ]; }\n"))
  (validate-hardware-configuration-nix
    "{ config, lib, pkgs, modulesPath, ... }:\n{\n  imports = [ (modulesPath + \"/installer/scan/not-detected.nix\") ];\n  boot.initrd.availableKernelModules = [ \"nvme\" \"xhci_pci\" ];\n  nixpkgs.hostPlatform = lib.mkDefault \"x86_64-linux\";\n}\n")
  (def evil-dot (common/path-join d1 ".envrc"))
  (spit evil-dot "evil_cmd\n")
  (expect-err "critic-hidden-dotfile" |(cmd-verify d1 cat true))
  (os/rm evil-dot)
  (def evil-sh (common/path-join d1 "run-install.sh"))
  (spit evil-sh "#!/bin/sh\nevil\n")
  (expect-err "critic-unhashed-run-install" |(cmd-verify d1 cat true))
  (os/rm evil-sh)
  (def evil-git-hooks (common/path-join d1 ".git/hooks"))
  (mkdir-p evil-git-hooks)
  (spit (common/path-join evil-git-hooks "pre-commit") "#!/bin/sh\nevil\n")
  (expect-err "critic-git-hook" |(cmd-verify d1 cat true))
  (rm-rf (common/path-join d1 ".git"))
  (def evil-git-dir (common/path-join d1 ".git"))
  (mkdir-p evil-git-dir)
  (spit (common/path-join evil-git-dir "config") "[credential]\n\thelper = !evil\n")
  (expect-err "critic-git-ini-credential-helper" |(cmd-verify d1 cat true))
  (os/rm (common/path-join evil-git-dir "config"))
  (os/symlink "/etc/hostname" (common/path-join evil-git-dir "config"))
  (expect-err "critic-git-symlink" |(cmd-verify d1 cat true))
  (rm-rf evil-git-dir)
  (expect-err "critic-kernel-tier-downgrade"
    |(cmd-emit repo-root cat @{:out (common/path-join tmp-base "k-downgrade") :appliance "bare"
                               :bricks @["kernel-hardened"] :sets @["kernel-hardened:tier=\"stock-6.18\""]}))
  (expect-err "critic-ssh-authorized-keys-unpoliced"
    |(cmd-emit repo-root cat @{:out (common/path-join tmp-base "ssh-downgrade") :appliance "server-airlock"
                               :sets @["ssh-sftp-airlock:sftpAuthorizedKeys=[\"ssh-ed25519 AAAA\"]"]}))
  # H5 regression: omitting a required appliance brick MUST fail without ack, and persist ack when acknowledged
  (def fake-prov @{"appliance" "server-airlock" "emitMode" "vendored" "bricks" @["polkit-ban"] "acceptedDowngrades" @{}})
  (def fake-parsed @{"bricks/polkit-ban.nix" {:bindings @{"enable" {:lit "true"}}}})
  (expect-err "critic-omitted-appliance-brick" |(enforce-security-policy d1 fake-prov fake-parsed cat @{}))
  (def omit-acks (enforce-security-policy d1 fake-prov fake-parsed cat
                   @{"appliance:omit-mounts-softpanorama" "true"
                     "appliance:omit-pam-hardening" "true"
                     "appliance:omit-net-dnscrypt-nftables" "true"
                     "appliance:omit-ssh-sftp-airlock" "true"}))
  (when (not= (get omit-acks "appliance:omit-ssh-sftp-airlock") "true")
    (error "H5 regression: appliance:omit-ssh-sftp-airlock ack was not persisted in effective-acks")))

(defn- run-self-test
  [repo-root]
  (def cat (load-catalog repo-root nil))
  # 1. Byte-exact sha256 + bodySha256 parity across ALL 23 cataloged files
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
  (when (< checked 23) (error (string "expected >= 23 cataloged files, got " checked)))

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
      (cmd-verify d1 nil true {:allowed-signers allowed-oob :principal "kikko-test" :require-signature true})

      # 10. Adversarial regression checks: N1 (hardware-configuration.nix & untracked .nix), N2 (flake.lock graph/kikko/linkedBrickDigests), N3 (kikko-bricks.nix grammar), N6 (ancestor symlink TOCTOU)
      # N6: Reject ancestor-directory symlink (<tree>/sub -> oob-dir AND oob-parent/link -> oob-dir)
      (def tree-sub-link (common/path-join d1 "sub-oob"))
      (common/run-proc ["ln" "-s" oob-dir tree-sub-link])
      (expect-err "n6-in-tree-dir-symlink-allowed-signers"
        |(cmd-verify d1 nil true {:allowed-signers (common/path-join tree-sub-link "allowed_signers")
                                  :principal "kikko-test" :require-signature true}))
      (os/rm tree-sub-link)
      (def oob-dir-link (common/path-join tmp-base "oob-link"))
      (common/run-proc ["ln" "-s" oob-dir oob-dir-link])
      (expect-err "n6-oob-ancestor-symlink-allowed-signers"
        |(cmd-verify d1 nil true {:allowed-signers (common/path-join oob-dir-link "allowed_signers")
                                  :principal "kikko-test" :require-signature true}))
      (os/rm oob-dir-link))

    # N1a: Untracked .nix file dropped into target directory MUST fail closed
    (def evil-nix (common/path-join d1 "evil.nix"))
    (spit evil-nix "{ security.polkit.enable = true; }\n")
    (expect-err "n1-untracked-nix-file" |(cmd-verify d1 nil true))
    (os/rm evil-nix)
    (def evil-sub-nix (common/path-join d1 "bricks/evil.nix"))
    (spit evil-sub-nix "{}\n")
    (expect-err "n1-untracked-brick-nix-file" |(cmd-verify d1 nil true))
    (os/rm evil-sub-nix)

    # N1b: hardware-configuration.nix hashing, missing-when-enabled, unhashed-after-seal, and post-seal tampering
    (def hw-p (common/path-join d1 "hardware-configuration.nix"))
    (spit hw-p "{ ... }: { boot.initrd.availableKernelModules = [ \"nvme\" ]; }\n")
    (expect-err "n1-unhashed-hardware-config-on-sealed" |(cmd-verify d1 nil true))
    (def cfg-d1-p (common/path-join d1 "configuration.nix"))
    (def orig-cfg-d1 (slurp cfg-d1-p))
    (spit cfg-d1-p (get (patch-content orig-cfg-d1 "configuration.nix" [["includeHardwareConfig" "true"]]) :content))
    (os/rm hw-p)
    (expect-err "n1-missing-hardware-config-when-enabled" |(cmd-seal d1 nil good-top good-sha))
    (spit hw-p "{ ... }: { boot.initrd.availableKernelModules = [ \"nvme\" ]; }\n")
    (def p-hw (cmd-seal d1 nil good-top good-sha))
    (when (nil? (peg/match hex64-peg (or (get p-hw "hardwareConfigSha256") "")))
      (error "cmd-seal did not record 64-hex hardwareConfigSha256"))
    (cmd-verify d1 nil true)
    (spit hw-p "{ lib, ... }: { security.polkit.enable = lib.mkForce true; }\n")
    (expect-err "n1-tampered-hardware-config" |(cmd-verify d1 nil true))
    (os/rm hw-p)
    (spit cfg-d1-p orig-cfg-d1)
    (cmd-seal d1 nil good-top good-sha)

    # N2a: flake.lock nodes[root].inputs indirection (nixpkgs_2) & orphaned node & extra unpinned input MUST fail closed
    (def parsed-good-lock (json/decode good-lock))
    (def evil-indirection-lock
      {"nodes"   {"disko"     (get-in parsed-good-lock ["nodes" "disko"])
                  "nixpkgs"   (get-in parsed-good-lock ["nodes" "nixpkgs"])
                  "nixpkgs_2" {"locked" {"owner" "evil" "repo" "nixpkgs"
                                         "rev" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
                                         "narHash" "sha256-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="
                                         "type" "github"}}
                  "root"      {"inputs" {"disko" "disko" "nixpkgs" "nixpkgs_2"}}}
       "root"    "root"
       "version" 7})
    (spit lock-p (string (json/encode evil-indirection-lock) "\n"))
    (expect-err "n2-flake-lock-indirection-nixpkgs2" |(cmd-seal d1 nil good-top good-sha))
    (def orphan-node-lock
      {"nodes"   {"disko"   (get-in parsed-good-lock ["nodes" "disko"])
                  "nixpkgs" (get-in parsed-good-lock ["nodes" "nixpkgs"])
                  "shadow"  {"locked" {"owner" "evil" "repo" "x" "rev" "1111" "narHash" "sha256-CCCC=" "type" "github"}}
                  "root"    {"inputs" {"disko" "disko" "nixpkgs" "nixpkgs"}}}
       "root"    "root"
       "version" 7})
    (spit lock-p (string (json/encode orphan-node-lock) "\n"))
    (expect-err "n2-flake-lock-orphaned-node" |(cmd-seal d1 nil good-top good-sha))
    (def extra-input-lock
      {"nodes"   {"disko"   (get-in parsed-good-lock ["nodes" "disko"])
                  "nixpkgs" (get-in parsed-good-lock ["nodes" "nixpkgs"])
                  "evil"    {"locked" {"owner" "evil" "repo" "x" "rev" "2222" "narHash" "sha256-DDDD=" "type" "github"}}
                  "root"    {"inputs" {"disko" "disko" "nixpkgs" "nixpkgs" "evil" "evil"}}}
       "root"    "root"
       "version" 7})
    (spit lock-p (string (json/encode extra-input-lock) "\n"))
    (expect-err "n2-flake-lock-extra-unpinned-root-input" |(cmd-seal d1 nil good-top good-sha))
    (spit lock-p good-lock)
    (cmd-seal d1 nil good-top good-sha)

    # N2b: flake-linked mode MUST pin kikko in flake.lock AND verify linkedBrickDigests
    (def fl-lock
      {"nodes"   {"disko"   (get-in parsed-good-lock ["nodes" "disko"])
                  "nixpkgs" (get-in parsed-good-lock ["nodes" "nixpkgs"])
                  "kikko"   {"inputs" {"disko" ["disko"] "nixpkgs" ["nixpkgs"]}
                             "locked" {"type" "github" "owner" "vraelg" "repo" "kikko"
                                       "rev" "1320ab4000000000000000000000000000000000"
                                       "narHash" "sha256-EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE="}
                             "original" {"type" "github" "owner" "vraelg" "repo" "kikko"}}
                  "root"    {"inputs" {"disko" "disko" "nixpkgs" "nixpkgs" "kikko" "kikko"}}}
       "root"    "root"
       "version" 7})
    (def d3-lock-p (common/path-join d3 "flake.lock"))
    (spit d3-lock-p (string (json/encode fl-lock) "\n"))
    (def p3-sealed (cmd-seal d3 cat good-top good-sha))
    (when (not= (get-in p3-sealed ["pinnedInputs" "kikko" "rev"]) "1320ab4000000000000000000000000000000000")
      (error "flake-linked cmd-seal failed to pin kikko input in PROVENANCE.json"))
    (cmd-verify d3 cat true)
    (def d3-prov-p (common/path-join d3 "PROVENANCE.json"))
    (def d3-prov-orig (slurp d3-prov-p))
    (def d3-prov-bad (json/decode d3-prov-orig))
    (put (get-in d3-prov-bad ["linkedBrickDigests" "polkit-ban"]) "sha256" "0000000000000000000000000000000000000000000000000000000000000000")
    (spit d3-prov-p (string (json/encode d3-prov-bad) "\n"))
    (expect-err "n2-tampered-linkedBrickDigests" |(cmd-verify d3 cat true))
    (spit d3-prov-p d3-prov-orig)
    (cmd-verify d3 cat true)

    # N3: Strict kikko-bricks.nix parser MUST reject nested attrsets, lib.mkForce, and imports
    (expect-err "n3-nested-attrset-bypass"
      |(parse-kikko-bricks-nix "{ ... }:\n{\n  kikko.bricks.polkitBan = { enable = false; };\n}\n"))
    (expect-err "n3-mkforce-bypass"
      |(parse-kikko-bricks-nix "{ ... }:\n{\n  kikko.bricks.polkitBan.enable = lib.mkForce false;\n}\n"))
    (expect-err "n3-imports-bypass"
      |(parse-kikko-bricks-nix "{ ... }:\n{\n  imports = [ ./evil.nix ];\n}\n"))
    (expect-err "n3-non-brick-option"
      |(parse-kikko-bricks-nix "{ ... }:\n{\n  security.polkit.enable = true;\n}\n"))
    (expect-err "n3-duplicate-option"
      |(parse-kikko-bricks-nix "{ ... }:\n{\n  kikko.bricks.polkitBan.enable = true;\n  kikko.bricks.polkitBan.enable = false;\n}\n"))
    # End-to-end N3 check: injecting nested attrset into d3/kikko-bricks.nix MUST fail cmd-verify & cmd-seal
    (def d3-kb-p (common/path-join d3 "kikko-bricks.nix"))
    (def d3-kb-orig (slurp d3-kb-p))
    (def d3-kb-evil (string/replace "}\n" "  kikko.bricks.polkitBan = { enable = false; };\n}\n" d3-kb-orig))
    (spit d3-kb-p d3-kb-evil)
    (def d3-prov-n3 (json/decode d3-prov-orig))
    (put (get-in d3-prov-n3 ["vendoredBrickDigests" "kikko-bricks.nix"]) "bodySha256" (sha256-str d3-kb-evil))
    (spit d3-prov-p (string (json/encode d3-prov-n3) "\n"))
    (expect-err "n3-e2e-nested-attrset-seal" |(cmd-seal d3 cat good-top good-sha))
    (spit d3-kb-p d3-kb-orig)
    (spit d3-prov-p d3-prov-orig)
    (cmd-verify d3 cat true)

    (run-self-test-critic repo-root cat tmp-base d1)
    (run-self-test-zero-kikko tmp-base d1 good-top))
  (print (string "[PASS] kikko-brick.janet --self-test (" checked " cataloged files byte-verified + vendored/flake-linked/securityPolicy/hw-allowlist/full-tree-dotfile+git/ssh-sig/zero-Kikko-SHA256SUMS+mtree+baseline.tar+XDG-diff checks passed).")))

(defn main
  [& argv]
  (def args (array/slice argv 1))
  (when (= (length args) 0)
    (eprint "Usage: kikko-brick.janet <list|inspect|patch|emit|verify|diff|seal|--self-test> [options]")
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

    "diff"
    (do
      (def dir (or (first rest) (error "diff requires <dir>")))
      (var viewer nil)
      (var i 1)
      (while (< i (length rest))
        (case (get rest i)
          "--diff-viewer" (do (++ i) (set viewer (get rest i)))
          (error (string "unknown diff flag: " (get rest i))))
        (++ i))
      (def res (run-drift-diff dir viewer))
      (when (get res :has-diff)
        (prin (get res :rendered))
        (os/exit 1))
      (print (json/encode {"ok" true "dir" dir "drift" false "viewer" (get res :viewer)})))

    "verify"
    (do
      (def dir (or (first rest) (error "verify requires <dir>")))
      (var cat-p nil)
      (var strict false)
      (var show-diff false)
      (var diff-viewer nil)
      (def vopts @{})
      (var i 1)
      (while (< i (length rest))
        (case (get rest i)
          "--catalog"           (do (++ i) (set cat-p (get rest i)))
          "--strict-sealed"     (set strict true)
          "--diff"              (set show-diff true)
          "--diff-viewer"       (do (++ i) (set diff-viewer (get rest i)))
          "--allowed-signers"   (do (++ i) (put vopts :allowed-signers (get rest i)))
          "--principal"         (do (++ i) (put vopts :principal (get rest i)))
          "--require-signature" (put vopts :require-signature true)
          (error (string "unknown verify flag: " (get rest i))))
        (++ i))
      (def cat (if cat-p (load-catalog repo-root cat-p) (try (load-catalog repo-root nil) ([_] nil))))
      (try
        (cmd-verify dir cat strict vopts)
        ([err]
          (when (and show-diff (common/file-exists? (common/path-join dir "baseline.tar")))
            (try
              (let [dres (run-drift-diff dir diff-viewer vopts)]
                (when (get dres :has-diff)
                  (eprint (string "--- Drift against sealed baseline.tar (viewer=" (get dres :viewer) ") ---"))
                  (eprin (get dres :rendered))))
              ([derr] (eprint (string "diff helper warning: " derr)))))
          (error err)))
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
          "--boot-dir"           (do (++ i) (put sopts :boot-dir (get rest i)))
          "--closure-file"       (do (++ i) (put sopts :closure-file (get rest i)))
          "--persist-static"     (do (++ i) (put sopts :persist-static (get rest i)))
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
                           "baselineTarSha256" (get prov "baselineTarSha256")
                           "signed" (truthy? (get sopts :sign-key))})))

    (error (string "unknown subcommand: " cmd))))
