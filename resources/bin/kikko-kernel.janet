#!/usr/bin/env janet
# resources/bin/kikko-kernel.janet
# =============================================================================
# Kikko Custom Kernel Advisor, Algorithmic Kconfig Differ & Cache Publisher
# =============================================================================
# Zero-dependency Janet CLI (`kikko-kernel`) that runs on the Kikko LiveISO,
# installed Host, or any x86_64/aarch64 workstation with Nix:
#   - `recommend`      : Inspect `kikko.nix`, detect required Host & Guest kernels,
#                        present hardening tiers (`strict-hardened`, `balanced`,
#                        `stock-6.18`) with per-option pitches & Kconfig diffs.
#   - `diff <a> <b>`   : Algorithmically diff any two kernel Kconfigs (`+`/`-`/`~`)
#                        with concise technical rationale for every symbol.
#   - `list`           : List lazy `packages.x86_64-linux.kernel-*` matrix outputs.
#   - `build`          : Build selected/recommended kernels and push to an on-disk
#                        (`file://`), S3 (`s3://`), SSH, Attic, or Cachix cache,
#                        emitting copy-pasteable `kikko.nix` & `kikko-install` handoff.
#   - `publish-matrix` : Reusable CI/project publisher building & uploading the
#                        canonical "average-case" `kernel-*` matrix to a binary cache.
#   - `--self-test`    : Deterministic offline unit test suite (run by verify.janet).
# =============================================================================

# -----------------------------------------------------------------------------
# Minimal Self-Contained RFC 8259 JSON Decoder & Encoder
# -----------------------------------------------------------------------------
(defn- codepoint-to-utf8
  [cp]
  (cond
    (< cp 0x80) (string/from-bytes cp)
    (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (string/from-bytes
                     (bor 0xE0 (brshift cp 12))
                     (bor 0x80 (band (brshift cp 6) 0x3F))
                     (bor 0x80 (band cp 0x3F)))
    (string/from-bytes
      (bor 0xF0 (brshift cp 18))
      (bor 0x80 (band (brshift cp 12) 0x3F))
      (bor 0x80 (band (brshift cp 6) 0x3F))
      (bor 0x80 (band cp 0x3F)))))

(defn- unescape-json-string
  [raw]
  (def buf @"")
  (def len (length raw))
  (var i 0)
  (while (< i len)
    (def b (get raw i))
    (if (not= b (chr "\\"))
      (do (buffer/push-byte buf b) (++ i))
      (do
        (++ i)
        (when (>= i len) (error "Invalid JSON string: trailing backslash"))
        (def esc (get raw i))
        (++ i)
        (case esc
          (chr "\"") (buffer/push-byte buf (chr "\""))
          (chr "\\") (buffer/push-byte buf (chr "\\"))
          (chr "/")  (buffer/push-byte buf (chr "/"))
          (chr "b")  (buffer/push-byte buf 8)
          (chr "f")  (buffer/push-byte buf 12)
          (chr "n")  (buffer/push-byte buf 10)
          (chr "r")  (buffer/push-byte buf 13)
          (chr "t")  (buffer/push-byte buf 9)
          (chr "u")
          (do
            (when (> (+ i 4) len) (error "Invalid JSON \\uXXXX escape"))
            (def cp1 (scan-number (string "0x" (string/slice raw i (+ i 4)))))
            (when (nil? cp1) (error "Invalid JSON hex escape"))
            (+= i 4)
            (if (and (>= cp1 0xD800) (<= cp1 0xDBFF)
                     (<= (+ i 6) len)
                     (= (string/slice raw i (+ i 2)) "\\u"))
              (do
                (def cp2 (scan-number (string "0x" (string/slice raw (+ i 2) (+ i 6)))))
                (if (and cp2 (>= cp2 0xDC00) (<= cp2 0xDFFF))
                  (do
                    (+= i 6)
                    (buffer/push-string buf
                      (codepoint-to-utf8 (+ 0x10000 (blshift (- cp1 0xD800) 10) (- cp2 0xDC00)))))
                  (buffer/push-string buf (codepoint-to-utf8 cp1))))
              (buffer/push-string buf (codepoint-to-utf8 cp1))))
          (error (string "Invalid JSON escape: " (string/from-bytes esc)))))))
  (string buf))

(defn- make-json-object
  [& kvs]
  (def tbl @{})
  (var i 0)
  (while (< i (length kvs))
    (put tbl (get kvs i) (get kvs (+ i 1)))
    (+= i 2))
  tbl)

(defn- make-json-array [& items] (array ;items))

(def- json-peg
  (peg/compile
    ~{:ws (any (set " \t\r\n"))
      :hex (range "09" "af" "AF")
      :esc (* "\\" (+ (set "\"\\/bfnrt") (* "u" :hex :hex :hex :hex)))
      :char (+ :esc (* (not (set "\"\\")) (range "\x20\xff")))
      :string (* "\"" (/ '(any :char) ,unescape-json-string) "\"")
      :int (+ "0" (* (range "19") (any (range "09"))))
      :frac (* "." (some (range "09")))
      :exp (* (set "eE") (? (set "+-")) (some (range "09")))
      :number (/ '(* (? "-") :int (? :frac) (? :exp)) ,scan-number)
      :true (* "true" (constant true))
      :false (* "false" (constant false))
      :null (* "null" (constant :null))
      :array (* "[" :ws (/ (? (* :value (any (* :ws "," :ws :value)))) ,make-json-array) :ws "]")
      :member (* :string :ws ":" :ws :value)
      :object (* "{" :ws (/ (? (* :member (any (* :ws "," :ws :member)))) ,make-json-object) :ws "}")
      :value (+ :object :array :string :number :true :false :null)
      :main (* :ws :value :ws -1)}))

(defn json-decode
  [src]
  (def m (peg/match json-peg src))
  (when (nil? m) (error "Failed to parse JSON input"))
  (first m))

(defn- json-encode-into
  [buf val]
  (cond
    (or (nil? val) (= val :null)) (buffer/push-string buf "null")
    (= val true) (buffer/push-string buf "true")
    (= val false) (buffer/push-string buf "false")
    (number? val) (buffer/push-string buf (if (or (nan? val) (= val math/inf) (= val math/-inf)) "null" (string val)))
    (or (string? val) (symbol? val) (keyword? val))
    (do
      (buffer/push-byte buf (chr "\""))
      (each b (string val)
        (cond
          (= b (chr "\"")) (buffer/push-string buf "\\\"")
          (= b (chr "\\")) (buffer/push-string buf "\\\\")
          (= b 8)          (buffer/push-string buf "\\b")
          (= b 12)         (buffer/push-string buf "\\f")
          (= b 10)         (buffer/push-string buf "\\n")
          (= b 13)         (buffer/push-string buf "\\r")
          (= b 9)          (buffer/push-string buf "\\t")
          (< b 0x20)       (buffer/push-string buf (string/format "\\u%04x" b))
          (buffer/push-byte buf b)))
      (buffer/push-byte buf (chr "\"")))
    (indexed? val)
    (do
      (buffer/push-byte buf (chr "["))
      (for i 0 (length val)
        (when (> i 0) (buffer/push-byte buf (chr ",")))
        (json-encode-into buf (get val i)))
      (buffer/push-byte buf (chr "]")))
    (dictionary? val)
    (do
      (def ks (sorted (map string (keys val))))
      (buffer/push-byte buf (chr "{"))
      (for i 0 (length ks)
        (when (> i 0) (buffer/push-byte buf (chr ",")))
        (def k (get ks i))
        (def v (if (has-key? val k) (get val k) (get val (keyword k))))
        (json-encode-into buf k)
        (buffer/push-byte buf (chr ":"))
        (json-encode-into buf v))
      (buffer/push-byte buf (chr "}")))
    (error (string "Unsupported JSON value type: " (type val)))))

(defn json-encode
  [val]
  (def buf @"")
  (json-encode-into buf val)
  (string buf))

# -----------------------------------------------------------------------------
# Process & Filesystem Helpers
# -----------------------------------------------------------------------------
(defn- run-capture
  [argv &named cwd]
  (try
    (do
      (def opts @{:out :pipe :err :pipe})
      (when cwd (put opts :cd cwd))
      (def proc (os/spawn argv :p opts))
      (var out-s "")
      (var err-s "")
      (ev/gather
        (set out-s (or (:read (get proc :out) :all) ""))
        (set err-s (or (:read (get proc :err) :all) "")))
      (:close (get proc :out))
      (:close (get proc :err))
      (def code (os/proc-wait proc))
      {:exit-code code :stdout (string out-s) :stderr (string err-s)})
    ([err]
      {:exit-code 127 :stdout "" :stderr (string err)})))

(defn- run-passthrough
  [argv]
  (def proc (os/spawn argv :p))
  (os/proc-wait proc))

(defn- file-exists?
  [p]
  (when-let [st (os/stat p)] (= (get st :mode) :file)))

(defn- dir-exists?
  [p]
  (when-let [st (os/stat p)] (= (get st :mode) :directory)))

(defn- ensure-dir
  [p]
  (def segs (string/split "/" p))
  (var cur (if (string/has-prefix? "/" p) "" "."))
  (each s segs
    (when (not= s "")
      (set cur (if (or (= cur "") (= cur "/")) (string "/" s) (string cur "/" s)))
      (when (not (dir-exists? cur))
        (try (os/mkdir cur) ([_] nil))))))

(defn- abs-path
  [p]
  (cond
    (string/has-prefix? "/" p) p
    (= p ".") (os/cwd)
    (string (os/cwd) "/" p)))

(defn- nix-bin []
  (or (os/getenv "KIKKO_NIX_BIN") "nix"))

# -----------------------------------------------------------------------------
# Pure Algorithmic Kconfig Diff Engine & Cache Backend Classifier
# -----------------------------------------------------------------------------
(defn compute-kconfig-diff
  "Algorithmically diff two Kconfig maps `a` -> `b`, returning sorted `:added`,
  `:removed`, `:changed` records with per-symbol pitches from `pitches`."
  [a b &opt pitches]
  (def pmap (or pitches @{}))
  (def key-set @{})
  (eachk k (or a @{}) (put key-set (string k) true))
  (eachk k (or b @{}) (put key-set (string k) true))
  (def all-keys (sorted (keys key-set)))
  (def added @[])
  (def removed @[])
  (def changed @[])
  (var unchanged 0)
  (each k all-keys
    (def va (get a k))
    (def vb (get b k))
    (def pitch (or (get pmap k) (string "Compile-time Linux Kconfig symbol CONFIG_" k ".")))
    (cond
      (and (nil? va) (not (nil? vb)))
      (array/push added {:symbol k :from nil :to vb :pitch pitch})

      (and (not (nil? va)) (nil? vb))
      (array/push removed {:symbol k :from va :to nil :pitch pitch})

      (not= va vb)
      (array/push changed {:symbol k :from va :to vb :pitch pitch})

      (++ unchanged)))
  {:added added
   :removed removed
   :changed changed
   :unchangedCount unchanged})

(defn- strip-trailing-slash
  [s]
  (var res (string/trim (string s)))
  (while (and (> (length res) 1) (string/has-suffix? "/" res))
    (set res (string/slice res 0 (- (length res) 1))))
  res)

(defn parse-attic-config-endpoint
  "Parse `[servers.<name>].endpoint` (and optional `default-server`) from Attic
  `config.toml` text, returning the resolved endpoint URL string or `nil`."
  [toml-text &opt wanted-server]
  (when (and toml-text (not= toml-text ""))
    (var default-srv nil)
    (var cur-srv nil)
    (def endpoints @{})
    (each raw-line (string/split "\n" toml-text)
      (def line (string/trim raw-line))
      (cond
        (or (= line "") (string/has-prefix? "#" line))
        nil

        (and (string/has-prefix? "[servers." line) (string/has-suffix? "]" line))
        (do
          (def inner (string/slice line 9 (- (length line) 1)))
          (set cur-srv (string/trim inner "\"' ")))

        (string/has-prefix? "[" line)
        (set cur-srv nil)

        (string/find "=" line)
        (let [eq (string/find "=" line)
              k  (string/trim (string/slice line 0 eq))
              v0 (string/trim (string/slice line (+ eq 1)))
              # Strip inline comments outside quotes only when trailing
              v1 (if (string/has-prefix? "\"" v0)
                   (let [q2 (string/find "\"" v0 1)]
                     (if q2 (string/slice v0 1 q2) (string/trim v0 "\"")))
                   (if (string/has-prefix? "'" v0)
                     (let [q2 (string/find "'" v0 1)]
                       (if q2 (string/slice v0 1 q2) (string/trim v0 "'")))
                     (string/trim v0)))]
          (cond
            (and (nil? cur-srv) (= k "default-server") (not= v1 ""))
            (set default-srv v1)

            (and cur-srv (= k "endpoint") (not= v1 ""))
            (put endpoints cur-srv (strip-trailing-slash v1))))))
    (def srv (or (when (and wanted-server (not= wanted-server "")) wanted-server)
                 default-srv
                 (when (= (length endpoints) 1) (first (keys endpoints)))))
    (when srv (get endpoints srv))))

(defn- read-attic-config-endpoint
  [&opt wanted-server]
  (def cfg-root (or (os/getenv "XDG_CONFIG_HOME")
                    (when-let [h (os/getenv "HOME")] (string h "/.config"))))
  (when cfg-root
    (def path (string cfg-root "/attic/config.toml"))
    (when (file-exists? path)
      (try
        (parse-attic-config-endpoint (slurp path) wanted-server)
        ([_] nil)))))

(defn classify-cache-target
  "Classify a cache URI or local filesystem path into `{:backend :target :display :substituter :is-local}`."
  [raw-cache &opt push-override sign-key substituter-override attic-toml-override]
  (def raw (string/trim (string raw-cache)))
  (def sub-ov (when (and substituter-override (not= (string/trim (string substituter-override)) ""))
                (string/trim (string substituter-override))))
  (def base
    (cond
      (or (= push-override "attic") (string/has-prefix? "attic://" raw))
      (let [spec (if (string/has-prefix? "attic://" raw) (string/slice raw 8) raw)]
        (cond
          # Full HTTP(S) URL inside attic://, e.g. attic://https://cache.corp.internal/kikko
          (or (string/has-prefix? "https://" spec) (string/has-prefix? "http://" spec))
          (let [clean (strip-trailing-slash spec)
                parts (string/split "/" clean)
                cache-name (if (> (length parts) 3) (last parts) clean)]
            {:backend :attic
             :target cache-name
             :display (string "attic://" clean)
             :substituter clean
             :is-local false})

          # Hostname + path, e.g. attic://cache.corp.internal/kikko (or attic://cache.corp.internal:8080/kikko)
          (and (string/find "/" spec)
               (let [slash (string/find "/" spec)
                     host  (string/slice spec 0 slash)]
                 (or (string/find "." host) (string/find ":" host))))
          (let [clean (strip-trailing-slash spec)
                parts (string/split "/" clean)
                cache-name (last parts)]
            {:backend :attic
             :target cache-name
             :display (string "attic://" clean)
             :substituter (string "https://" clean)
             :is-local false})

          # Attic CLI shorthand: `attic://server:cache` or `attic://cache`
          (let [colon (string/find ":" spec)
                srv   (when colon (string/slice spec 0 colon))
                cname (if colon (string/slice spec (+ colon 1)) spec)
                ep    (if attic-toml-override
                        (parse-attic-config-endpoint attic-toml-override srv)
                        (read-attic-config-endpoint srv))]
            {:backend :attic
             :target spec
             :display (string "attic://" spec)
             :substituter (when (and ep (not= cname "")) (string ep "/" cname))
             :is-local false})))

      (or (= push-override "cachix") (string/has-prefix? "cachix://" raw))
      (let [name (if (string/has-prefix? "cachix://" raw) (string/slice raw 9) raw)]
        {:backend :cachix
         :target name
         :display (string "cachix://" name)
         :substituter (string "https://" name ".cachix.org")
         :is-local false})

      (or (string/has-prefix? "s3://" raw)
          (string/has-prefix? "ssh://" raw)
          (string/has-prefix? "ssh-ng://" raw))
      {:backend :nix-copy
       :target raw
       :display raw
       :substituter raw
       :is-local false}

      (string/has-prefix? "file://" raw)
      (let [qpos (string/find "?" raw)
            path-uri (if qpos (string/slice raw 0 qpos) raw)
            local-dir (string/slice path-uri 7)
            sep1 (if qpos "&" "?")
            with-comp (if (string/find "compression=" raw) raw (string raw sep1 "compression=zstd"))
            sep2 (if (string/find "?" with-comp) "&" "?")
            final-uri (if (and sign-key (not= sign-key "")) (string with-comp sep2 "secret-key=" sign-key) with-comp)
            sub-sep (if qpos "&" "?")
            sub-uri (if (string/find "priority=" raw)
                      (if (string/find "trusted=" raw) raw (string raw "&trusted=1"))
                      (string raw sub-sep "priority=10&trusted=1"))]
        {:backend :nix-copy
         :target final-uri
         :display path-uri
         :substituter sub-uri
         :is-local true
         :local-dir local-dir})

      (or (string/has-prefix? "/" raw) (string/has-prefix? "./" raw) (string/has-prefix? "../" raw) (= raw "."))
      (let [abs (abs-path raw)
            base-uri (string "file://" abs)
            with-comp (string base-uri "?compression=zstd")
            final-uri (if (and sign-key (not= sign-key "")) (string with-comp "&secret-key=" sign-key) with-comp)]
        {:backend :nix-copy
         :target final-uri
         :display base-uri
         :substituter (string base-uri "?priority=10&trusted=1")
         :is-local true
         :local-dir abs})

      {:backend :nix-copy
       :target raw
       :display raw
       :substituter raw
       :is-local false}))
  (if sub-ov (merge base {:substituter sub-ov}) base))

(defn normalize-profile-alias
  "Resolve user-friendly profile names (e.g. `host-bcachefs`, `guest`, `strict-hardened`)
  against a recommendation report's tiers and matrix metadata."
  [report raw-name]
  (def name (string/trim (string raw-name)))
  (def matrix (or (get report "matrix") @{}))
  (def tiers (or (get report "tiers") @[]))
  (var found-tier nil)
  (each t tiers
    (when (or (= (get t "id") name)
              (= (get t "hostKernelValue") name))
      (set found-tier t)))
  (cond
    found-tier
    {:name (get found-tier "id")
     :title (get found-tier "title")
     :kconfig (or (get found-tier "kconfig") @{})}

    (has-key? matrix name)
    (let [m (get matrix name)]
      {:name name
       :title (get m "description")
       :kconfig (or (get m "kconfig") @{})})

    (has-key? matrix (string "kernel-" name))
    (let [full (string "kernel-" name)
          m (get matrix full)]
      {:name full
       :title (get m "description")
       :kconfig (or (get m "kconfig") @{})})

    (= name "active-host")
    (let [h (or (get report "host") @{})]
      {:name "active-host"
       :title (string "Active Host (" (get h "hostName") " / " (get h "filesystem") " / " (get h "activeTier") ")")
       :kconfig (or (get h "activeKconfig") @{})})

    nil))

(defn format-handoff-instructions
  "Render copy-pasteable `kikko.nix` and `kikko-install` instructions for a published cache."
  [cache-info &opt public-key]
  (def sub (get cache-info :substituter))
  (def pub (if (and public-key (not= public-key "")) public-key nil))
  (def buf @"")
  (buffer/push-string buf "\n=== Handoff: Wire This Binary Cache Into kikko.nix & LiveUSB Bootstrap ===\n")
  (if (or (nil? sub) (= sub ""))
    (do
      (buffer/push-string buf
        (string "Could not infer an HTTPS substituter URL for '" (get cache-info :display) "'.\n"
                "Run `attic cache info " (get cache-info :target) "` to inspect its endpoint URL & public key,\n"
                "or re-run with `--substituter-url https://<endpoint>/" (get cache-info :target) "` (or `--cache attic://https://<endpoint>/" (get cache-info :target) "`).\n")))
    (do
      (buffer/push-string buf "1) Copy into kikko.nix (`bootstrap = { ... };`):\n")
      (buffer/push-string buf "     bootstrap = {\n")
      (buffer/push-string buf (string "       extraSubstituters = [ \"" sub "\" ];\n"))
      (if pub
        (buffer/push-string buf (string "       extraTrustedPublicKeys = [ \"" pub "\" ];\n"))
        (when (not (get cache-info :is-local))
          (buffer/push-string buf "       extraTrustedPublicKeys = [ \"<your-cache-public-key>\" ];\n")))
      (buffer/push-string buf "     };\n\n")
      (buffer/push-string buf "2) Or pass directly on the LiveUSB installer CLI:\n")
      (def cli-cache (if (get cache-info :is-local) (get cache-info :display) sub))
      (if pub
        (buffer/push-string buf (string "     doas/sudo nix --experimental-features \"nix-command flakes\" run .#install -- \\\n"
                                        "       --cache \"" cli-cache "\" \\\n"
                                        "       --trusted-public-key \"" pub "\"\n"))
        (buffer/push-string buf (string "     doas/sudo nix --experimental-features \"nix-command flakes\" run .#install -- \\\n"
                                        "       --cache \"" cli-cache "\"\n")))))
  (string buf))

# -----------------------------------------------------------------------------
# Flake Evaluation Helpers
# -----------------------------------------------------------------------------
(defn- eval-recommendation
  [flake-dir]
  (def abs-dir (abs-path flake-dir))
  (when (not (file-exists? (string abs-dir "/flake.nix")))
    (error (string "flake.nix not found in '" abs-dir "' (pass --flake <dir>).")))
  (def res
    (run-capture
      [(nix-bin) "--extra-experimental-features" "nix-command flakes"
       "eval" "--json" (string "path:" abs-dir "#lib.kernelRecommendation")]))
  (when (not= (get res :exit-code) 0)
    (error (string "nix eval lib.kernelRecommendation failed:\n" (string/trim (get res :stderr)))))
  (json-decode (get res :stdout)))

# -----------------------------------------------------------------------------
# Pretty Printers
# -----------------------------------------------------------------------------
(defn- print-diff
  [label-a label-b diff-rec &opt max-items hint-a hint-b]
  (def added (get diff-rec :added))
  (def removed (get diff-rec :removed))
  (def changed (get diff-rec :changed))
  (def unchanged (get diff-rec :unchangedCount))
  (printf "\nKconfig Diff: %s  -->  %s" label-a label-b)
  (printf "  Summary: +%d added, -%d removed, ~%d changed, %d unchanged"
          (length added) (length removed) (length changed) unchanged)
  (var shown 0)
  (def limit (or max-items 100000))
  (each e changed
    (when (< shown limit)
      (printf "  ~ CONFIG_%-32s %s -> %s" (get e :symbol) (get e :from) (get e :to))
      (printf "      %s" (get e :pitch))
      (++ shown)))
  (each e added
    (when (< shown limit)
      (printf "  + CONFIG_%-32s %s" (get e :symbol) (get e :to))
      (printf "      %s" (get e :pitch))
      (++ shown)))
  (each e removed
    (when (< shown limit)
      (printf "  - CONFIG_%-32s (was %s)" (get e :symbol) (get e :from))
      (printf "      %s" (get e :pitch))
      (++ shown)))
  (def total (+ (length added) (length removed) (length changed)))
  (when (> total limit)
    (printf "  ... (%d more symbols omitted; run `kikko-kernel diff %s %s` for full output)"
            (- total limit) (or hint-a label-a) (or hint-b label-b))))

# -----------------------------------------------------------------------------
# Subcommand Handlers
# -----------------------------------------------------------------------------
(defn- cmd-recommend
  [flake-dir as-json?]
  (def rep (eval-recommendation flake-dir))
  (if as-json?
    (print (json-encode rep))
    (do
      (def host (get rep "host"))
      (def guests (get rep "guests"))
      (def tiers (get rep "tiers"))
      (def pitches (or (get rep "optionPitches") @{}))
      (print "=============================================================================")
      (print " Kikko Kernel Advisor (`kikko-kernel recommend`)")
      (print "=============================================================================")
      (printf "Host         : %s (fs=%s, lvm=%s, wifi=%s, airgap=%s)"
              (get host "hostName")
              (get host "filesystem")
              (if (get host "lvmEnable") (if (get host "lvmThin") "thin" "linear") "no")
              (if (get host "enableWifi") "on" "off")
              (if (get host "airgap") "yes" "no"))
      (printf "Active Kernel: %s (tier=%s)" (get host "kernelSpec") (get host "activeTier"))
      (if (and (get host "matrixTarget") (not= (get host "matrixTarget") :null))
        (printf "Host Cache   : .#%s (100%% matrix cache-hit match)" (get host "matrixTarget"))
        (if (get host "needsExactWorkstationBuild")
          (print "Host Cache   : custom flags active — build exact workstation kernel via `kikko-kernel build`")
          (print "Host Cache   : upstream cache.nixos.org stock LTS kernel")))
      (def gtargets (or (get guests "matrixTargets") @[]))
      (def gexact (or (get guests "exactFlakeRefs") @[]))
      (printf "Guest VMs    : %d configured -> %s"
              (get guests "vmCount")
              (cond
                (> (+ (length gtargets) (length gexact)) 0)
                (string/join
                  (array/concat @[]
                    (map |(string ".#" $) gtargets)
                    (map |(string "exact:" $) gexact))
                  ", ")
                (= (get guests "vmCount") 0) "none (zero-VM minimal mode)"
                "upstream cache.nixos.org"))
      (def srcb (or (get rep "sourceBuilds") @{}))
      (def srctargets (or (get srcb "recommendedTargets") @[]))
      (def has-patched? (truthy? (get srcb "hasPatchedPackages")))
      (printf "Source Builds: %s"
              (cond
                (and (> (length srctargets) 0) has-patched?)
                (string (string/join (map |(string ".#" $) srctargets) ", ")
                        " (+ custom packagePatches)")
                (> (length srctargets) 0)
                (string/join (map |(string ".#" $) srctargets) ", ")
                has-patched?
                "custom packagePatches (pre-build workstation closure)"
                "none (binary-cached only)"))

      (print "\n--- Available Host Kconfig Tiers ---")
      (each t tiers
        (printf "\n[%s] (kikko.nix: host.kernel = \"%s\")" (get t "id") (get t "hostKernelValue"))
        (printf "  %s" (get t "title"))
        (printf "  Pitch: %s" (get t "summary"))
        (printf "  Cache: %s" (get t "cacheNote")))

      (def strict-tier (find |(= (get $ "id") "strict-hardened") tiers))
      (def bal-tier (find |(= (get $ "id") "balanced") tiers))
      (when (and strict-tier bal-tier)
        (def d1 (compute-kconfig-diff (get strict-tier "kconfig") (get bal-tier "kconfig") pitches))
        (print-diff "strict-hardened" "balanced" d1 40))

      (def guest-meta (get (or (get rep "matrix") @{}) "kernel-guest"))
      (when (and strict-tier guest-meta)
        (def d2 (compute-kconfig-diff (get strict-tier "kconfig") (get guest-meta "kconfig") pitches))
        (print-diff "strict-hardened (Host)" "kernel-guest (VirtIO Guest)" d2 16 "strict-hardened" "guest"))

      (print "\n--- Next Steps ---")
      (print "  Inspect full Kconfig diff   : kikko-kernel diff host-btrfs guest")
      (print "  Pre-build kernels & sources : kikko-kernel build --include-sources --cache /mnt/usb-cache")
      (print "  Pre-build sources only      : kikko-kernel build-sources --cache /mnt/usb-cache")
      (print "  Publish CI kernel matrix    : kikko-kernel publish-matrix --cache attic://cache.example.org/kikko"))))

(defn- cmd-list
  [flake-dir as-json?]
  (def rep (eval-recommendation flake-dir))
  (def matrix (or (get rep "matrix") @{}))
  (if as-json?
    (print (json-encode matrix))
    (do
      (print "Canonical lazy `packages.x86_64-linux.kernel-*` matrix targets:")
      (each k (sorted (keys matrix))
        (def m (get matrix k))
        (def tag (if (= (get m "defaultPublish") false) "combined" "default"))
        (printf "  %-30s [%s / %s / %s]  %s"
                k (get m "role") (get m "tier") tag (get m "description"))))))

(defn- cmd-diff
  [flake-dir name-a name-b as-json?]
  (def rep (eval-recommendation flake-dir))
  (def pa (normalize-profile-alias rep name-a))
  (def pb (normalize-profile-alias rep name-b))
  (when (nil? pa)
    (error (string "Unknown kernel profile '" name-a "'. Run `kikko-kernel list` or use strict-hardened / balanced / active-host.")))
  (when (nil? pb)
    (error (string "Unknown kernel profile '" name-b "'. Run `kikko-kernel list` or use strict-hardened / balanced / active-host.")))
  (def diff-rec (compute-kconfig-diff (get pa :kconfig) (get pb :kconfig) (or (get rep "optionPitches") @{})))
  (if as-json?
    (print (json-encode {:from (get pa :name) :to (get pb :name) :diff diff-rec}))
    (print-diff (get pa :name) (get pb :name) diff-rec)))

(defn- build-and-push
  [flake-dir flake-refs cache-raw sign-key pub-key push-mode substituter-url dry-run? manifest-path &opt build-kind]
  (default build-kind "kernel")
  (def abs-dir (abs-path flake-dir))
  (when (= (length flake-refs) 0)
    (printf "No %s targets need compilation for this configuration (stock upstream cache.nixos.org applies)." build-kind)
    (break))
  (def cache-info (when (and cache-raw (not= cache-raw "")) (classify-cache-target cache-raw push-mode sign-key substituter-url)))
  (def built-paths @[])
  (each ref flake-refs
    (def full-ref (string "path:" abs-dir "#" ref))
    (def argv [(nix-bin) "--extra-experimental-features" "nix-command flakes"
               "build" "--no-link" "--print-out-paths" full-ref])
    (if dry-run?
      (printf "[DRY-RUN] %s" (string/join argv " "))
      (do
        (printf "==> Building %s ..." ref)
        (def res (run-capture argv))
        (when (not= (get res :exit-code) 0)
          (error (string "nix build " ref " failed:\n" (string/trim (get res :stderr)))))
        (each line (string/split "\n" (string/trim (get res :stdout)))
          (def p (string/trim line))
          (when (not= p "")
            (array/push built-paths p)
            (printf "    Built: %s" p))))))

  (when (and sign-key (not= sign-key "") (or dry-run? (> (length built-paths) 0)))
    (def sign-argv @[(nix-bin) "--extra-experimental-features" "nix-command flakes"
                     "store" "sign" "--recursive" "--key-file" sign-key])
    (if dry-run?
      (printf "[DRY-RUN] %s <built-store-paths>" (string/join sign-argv " "))
      (do
        (array/concat sign-argv built-paths)
        (printf "==> Signing built %s store closures..." build-kind)
        (def rc (run-passthrough sign-argv))
        (when (not= rc 0) (error (string "nix store sign exited with status " rc))))))

  (when cache-info
    (when (and (not dry-run?) (get cache-info :local-dir) (not (dir-exists? (get cache-info :local-dir))))
      (ensure-dir (get cache-info :local-dir)))
    (def push-argv
      (case (get cache-info :backend)
        :attic  @["attic" "push" (get cache-info :target)]
        :cachix @["cachix" "push" (get cache-info :target)]
        @[(nix-bin) "--extra-experimental-features" "nix-command flakes"
          "copy" "--to" (get cache-info :target)]))
    (if dry-run?
      (printf "[DRY-RUN] %s <built-store-paths>" (string/join push-argv " "))
      (do
        (array/concat push-argv built-paths)
        (printf "==> Publishing %d closure(s) to %s ..." (length built-paths) (get cache-info :display))
        (def rc (run-passthrough push-argv))
        (when (not= rc 0) (error (string "Cache publish failed with exit status " rc)))))
    (print (format-handoff-instructions cache-info pub-key)))

  (when (and manifest-path (not= manifest-path ""))
    (def manifest
      {:schemaVersion 1
       :flakeDir abs-dir
       :targets flake-refs
       :storePaths built-paths
       :cache (if cache-info (get cache-info :display) :null)
       :substituter (if (and cache-info (get cache-info :substituter)) (get cache-info :substituter) :null)
       :dryRun dry-run?})
    (if dry-run?
      (printf "[DRY-RUN] Would write publication manifest to %s:\n%s" manifest-path (json-encode manifest))
      (do
        (spit manifest-path (string (json-encode manifest) "\n"))
        (printf "==> Wrote publication manifest: %s" manifest-path)))))

(defn- cmd-build
  [flake-dir targets-csv cache-raw sign-key pub-key push-mode substituter-url include-kmods? dry-run? manifest-path &opt include-sources?]
  (def rep (eval-recommendation flake-dir))
  (def matrix (or (get rep "matrix") @{}))
  (def flake-refs @[])
  (if (or (nil? targets-csv) (= targets-csv "") (= targets-csv "auto"))
    (do
      (def host (get rep "host"))
      (each t (or (get rep "recommendedTargets") @[])
        (array/push flake-refs (string "packages.x86_64-linux." t))
        (when (and include-kmods? (> (length (or (get (get matrix t) "extraKmods") @[])) 0))
          (array/push flake-refs (string "packages.x86_64-linux." t "-bundle"))))
      (when (get host "needsExactWorkstationBuild")
        (def host-fs (get host "filesystem"))
        (array/push flake-refs "nixosConfigurations.workstation.config.boot.kernelPackages.kernel")
        (when include-kmods?
          (case host-fs
            "bcachefs" (array/push flake-refs "nixosConfigurations.workstation.config.boot.kernelPackages.bcachefs")
            "zfs"      (array/push flake-refs (string "nixosConfigurations.workstation.config.boot.kernelPackages."
                                                      (or (get host "zfsKmodAttr") "zfs_2_4")))
            nil)))
      (each gref (or (get (or (get rep "guests") @{}) "exactFlakeRefs") @[])
        (when (and (string? gref) (not= gref ""))
          (array/push flake-refs gref))))
    (each raw-tok (string/split "," targets-csv)
      (def tok (string/trim raw-tok))
      (when (not= tok "")
        (def full (if (string/has-prefix? "kernel-" tok) tok (string "kernel-" tok)))
        (when (not (has-key? matrix full))
          (error (string "Unknown kernel matrix target '" tok "'. Run `kikko-kernel list` to see available targets.")))
        (array/push flake-refs (string "packages.x86_64-linux." full))
        (when (and include-kmods? (> (length (or (get (get matrix full) "extraKmods") @[])) 0))
          (array/push flake-refs (string "packages.x86_64-linux." full "-bundle"))))))
  (when include-sources?
    (each st (or (get (or (get rep "sourceBuilds") @{}) "recommendedTargets") @[])
      (array/push flake-refs (string "packages.x86_64-linux." st))))
  (build-and-push flake-dir flake-refs cache-raw sign-key pub-key push-mode substituter-url dry-run? manifest-path
                  (if include-sources? "kernel/source" "kernel")))

(defn- cmd-build-sources
  [flake-dir targets-csv cache-raw sign-key pub-key push-mode substituter-url dry-run? manifest-path]
  (def rep (eval-recommendation flake-dir))
  (def allowed-sources
    {"guest-source-bundle"   true
     "source-overlay-bundle" true
     "kwt-source"            true
     "comview-source"        true
     "clj-pulse-source"      true
     "zigdoc-source"         true
     "let-go-source"         true
     "carp-source"           true
     "jank-source"           true
     "jolt-source"           true})
  (def selected
    (if (or (nil? targets-csv) (= targets-csv "") (= targets-csv "auto"))
      (or (get (or (get rep "sourceBuilds") @{}) "recommendedTargets") @[])
      (if (= targets-csv "all")
        ["guest-source-bundle" "source-overlay-bundle" "carp-source" "jank-source" "jolt-source"]
        (map (fn [t]
               (def tok (string/trim t))
               (when (not (has-key? allowed-sources tok))
                 (error (string "Unknown source-build target '" tok "' (allowed: "
                                (string/join (sorted (keys allowed-sources)) ", ") ").")))
               tok)
             (filter |(not= (string/trim $) "") (string/split "," targets-csv))))))
  (def flake-refs (map |(string "packages.x86_64-linux." $) selected))
  (build-and-push flake-dir flake-refs cache-raw sign-key pub-key push-mode substituter-url dry-run? manifest-path "source-build"))

(defn- cmd-publish-matrix
  [flake-dir targets-csv cache-raw sign-key pub-key push-mode substituter-url include-kmods? dry-run? manifest-path &opt include-sources?]
  (when (or (nil? cache-raw) (= cache-raw ""))
    (error "publish-matrix requires --cache <file:///...|/path|s3://...|attic://...|cachix://...>"))
  (def rep (eval-recommendation flake-dir))
  (def matrix (or (get rep "matrix") @{}))
  (def selected
    (cond
      (or (nil? targets-csv) (= targets-csv "") (= targets-csv "default"))
      (filter |(not= (get (get matrix $) "defaultPublish") false) (sorted (keys matrix)))

      (= targets-csv "all")
      (sorted (keys matrix))

      (map (fn [t]
             (def tok (string/trim t))
             (def full (if (string/has-prefix? "kernel-" tok) tok (string "kernel-" tok)))
             (when (not (has-key? matrix full))
               (error (string "Unknown kernel matrix target '" tok "'.")))
             full)
           (filter |(not= (string/trim $) "") (string/split "," targets-csv)))))
  (def flake-refs @[])
  (each full selected
    (array/push flake-refs (string "packages.x86_64-linux." full))
    (when (and include-kmods? (> (length (or (get (get matrix full) "extraKmods") @[])) 0))
      (array/push flake-refs (string "packages.x86_64-linux." full "-bundle"))))
  (when include-sources?
    (each st ["guest-source-bundle" "source-overlay-bundle" "carp-source" "jank-source" "jolt-source"]
      (array/push flake-refs (string "packages.x86_64-linux." st))))
  (build-and-push flake-dir flake-refs cache-raw sign-key pub-key push-mode substituter-url dry-run? manifest-path
                  (if include-sources? "kernel/source matrix" "kernel matrix")))

# -----------------------------------------------------------------------------
# Deterministic Offline Self-Test Suite (wired into scripts/verify.janet)
# -----------------------------------------------------------------------------
(defn- run-self-test
  []
  # 1. Algorithmic Kconfig diff (`+`, `-`, `~`, unchanged, pitches)
  (def a @{"DEBUG_FS" "n" "KVM" "m" "WLAN" "y" "SLAB_MERGE_DEFAULT" "n"})
  (def b @{"DEBUG_FS" "y" "KVM" "m" "VIRTIO_BLK" "y" "SLAB_MERGE_DEFAULT" "n"})
  (def pitches @{"DEBUG_FS" "Debugfs pitch" "WLAN" "WiFi pitch" "VIRTIO_BLK" "Virtio pitch"})
  (def d (compute-kconfig-diff a b pitches))
  (assert (= (get d :unchangedCount) 2) "expected 2 unchanged symbols")
  (assert (= (length (get d :added)) 1) "expected 1 added symbol")
  (assert (= (get (first (get d :added)) :symbol) "VIRTIO_BLK") "expected VIRTIO_BLK added")
  (assert (= (length (get d :removed)) 1) "expected 1 removed symbol")
  (assert (= (get (first (get d :removed)) :symbol) "WLAN") "expected WLAN removed")
  (assert (= (length (get d :changed)) 1) "expected 1 changed symbol")
  (assert (= (get (first (get d :changed)) :from) "n") "expected DEBUG_FS from n")
  (assert (= (get (first (get d :changed)) :to) "y") "expected DEBUG_FS to y")
  (assert (= (get (first (get d :changed)) :pitch) "Debugfs pitch") "expected custom pitch")

  # 2. Cache backend classifier (including full Attic endpoint resolution)
  (def c-dir (classify-cache-target "/tmp/kikko-cache" nil "/etc/nix/secret.key"))
  (assert (= (get c-dir :backend) :nix-copy) "local path -> nix-copy")
  (assert (truthy? (string/find "file:///tmp/kikko-cache?compression=zstd&secret-key=/etc/nix/secret.key" (get c-dir :target)))
          "local path should include compression & secret-key")
  (assert (= (get c-dir :substituter) "file:///tmp/kikko-cache?priority=10&trusted=1") "local substituter")

  (def c-attic-url (classify-cache-target "attic://https://attic.corp.internal/kikko"))
  (assert (= (get c-attic-url :backend) :attic) "attic://https:// -> :attic")
  (assert (= (get c-attic-url :target) "kikko") "attic full URL extracts cache name")
  (assert (= (get c-attic-url :substituter) "https://attic.corp.internal/kikko") "attic full URL substituter")

  (def c-attic-host (classify-cache-target "attic://cache.example.org/kikko-kernels"))
  (assert (= (get c-attic-host :target) "kikko-kernels") "attic host/cache extracts cache name")
  (assert (= (get c-attic-host :substituter) "https://cache.example.org/kikko-kernels") "attic host/cache substituter")

  (def sample-attic-toml
    "default-server = \"corp\"\n[servers.corp]\nendpoint = \"https://cache.corp.test/\"\n")
  (def c-attic-cfg (classify-cache-target "attic://corp:kikko" nil nil nil sample-attic-toml))
  (assert (= (get c-attic-cfg :target) "corp:kikko") "attic server:cache keeps push target")
  (assert (= (get c-attic-cfg :substituter) "https://cache.corp.test/kikko") "attic config.toml resolves endpoint")

  (def c-attic-ov (classify-cache-target "attic://kikko-kernels" nil nil "https://attic.lan/kikko-kernels" ""))
  (assert (= (get c-attic-ov :substituter) "https://attic.lan/kikko-kernels") "--substituter-url overrides attic endpoint")

  (def c-attic-unresolved (classify-cache-target "attic://kikko-kernels" nil nil nil ""))
  (assert (nil? (get c-attic-unresolved :substituter)) "unresolved attic:// should not fabricate fake host URL")
  (def unresolved-handoff (format-handoff-instructions c-attic-unresolved))
  (assert (truthy? (string/find "attic cache info kikko-kernels" unresolved-handoff))
          "unresolved attic handoff should advise `attic cache info`")
  (assert (not (string/find "<your-attic-host>" unresolved-handoff))
          "unresolved attic handoff must never emit fake <your-attic-host> URL")

  (def c-cachix (classify-cache-target "cachix://kikko"))
  (assert (= (get c-cachix :backend) :cachix) "cachix:// -> :cachix")
  (assert (= (get c-cachix :substituter) "https://kikko.cachix.org") "cachix substituter")

  (def c-s3 (classify-cache-target "s3://my-bucket?region=us-east-1"))
  (assert (= (get c-s3 :backend) :nix-copy) "s3:// -> :nix-copy")

  (def c-file-q (classify-cache-target "file:///tmp/usb/cache?compression=xz"))
  (assert (= (get c-file-q :local-dir) "/tmp/usb/cache") "file:// should extract :local-dir without query")
  (assert (= (get c-file-q :substituter) "file:///tmp/usb/cache?compression=xz&priority=10&trusted=1")
          "file:// with existing query must use & not double ?")

  # 3. Handoff snippet formatting
  (def handoff (format-handoff-instructions c-cachix "kikko.cachix.org-1:AAAA="))
  (assert (truthy? (string/find "extraSubstituters" handoff)) "handoff includes extraSubstituters")
  (assert (truthy? (string/find "kikko.cachix.org-1:AAAA=" handoff)) "handoff includes trusted key")
  (assert (truthy? (string/find "--trusted-public-key" handoff)) "handoff includes CLI key flag")

  # 4. JSON roundtrip
  (def rt (json-decode (json-encode {:ok true :targets ["kernel-host-bcachefs" "kernel-guest"] :count 2})))
  (assert (= (get rt "ok") true) "json bool")
  (assert (= (length (get rt "targets")) 2) "json array")

  (print "[PASS] kikko-kernel --self-test: Kconfig diff, cache backends, Attic endpoints, handoff, and JSON checks passed."))

# -----------------------------------------------------------------------------
# Usage & CLI Argument Parser
# -----------------------------------------------------------------------------
(defn- print-usage
  []
  (print `Usage: kikko-kernel <command> [OPTIONS]

Commands:
  recommend [--flake <dir>] [--json]
      Inspect kikko.nix, detect required Host & Guest kernels, pitch Kconfig
      tiers (strict-hardened, balanced, stock-6.18), and display Kconfig diffs.

  diff <profile-a> <profile-b> [--flake <dir>] [--json]
      Algorithmically diff two Kconfig profiles (+ / - / ~) with per-option pitches.
      Profiles: strict-hardened, balanced, active-host, host-btrfs,
      host-btrfs-nowifi, host-balanced-btrfs, host-bcachefs,
      host-bcachefs-nowifi, host-ext4, host-ext4-lvm, host-xfs, host-xfs-lvm,
      host-zfs, host-balanced-bcachefs, guest, guest-dev-fast, guest-re-hardware,
      guest-can, guest-gpu, guest-wine, guest-can-wine, guest-can-gpu,
      guest-gpu-wine, guest-can-gpu-wine.

  list [--flake <dir>] [--json]
      List all lazy packages.x86_64-linux.kernel-* binary-cache matrix targets.

  build [--flake <dir>] [--targets <csv|auto>] [--cache <uri|path>]
        [--substituter-url <url>] [--sign-key <path>] [--public-key <key>]
        [--push <auto|nix-copy|attic|cachix>] [--no-kmods] [--include-sources]
        [--manifest <path>] [--dry-run]
      Compile recommended (or explicit) Host & Guest kernels (including combined
      Guest capabilities and patched/custom Guest VMs) via nix build, optionally
      also compiling required heavy source-built packages (--include-sources),
      signing and pushing to a local/USB/S3/SSH/Attic/Cachix cache, and emitting handoff.
      For Attic caches, pass attic://<host>/<cache>, attic://https://<host>/<cache>,
      or attic://<server>:<cache> (resolved via ~/.config/attic/config.toml or --substituter-url).

  build-sources [--flake <dir>] [--targets <auto|all|csv>] [--cache <uri|path>]
        [--substituter-url <url>] [--sign-key <path>] [--public-key <key>]
        [--push <auto|nix-copy|attic|cachix>] [--manifest <path>] [--dry-run]
      Compile & publish required heavy source-built software (guest-source-bundle,
      source-overlay-bundle, carp-source, jank-source, jolt-source) to a cache
      before running kikko-install on a LiveUSB.

  publish-matrix --cache <uri|path> [--flake <dir>] [--targets <default|all|csv>]
        [--substituter-url <url>] [--sign-key <path>] [--public-key <key>]
        [--push <auto|nix-copy|attic|cachix>] [--no-kmods] [--manifest <path>] [--dry-run]
      Build & publish the canonical average-case kernel-* matrix (default: 12 core
      targets; --targets all: all 16 including combined Guest capability variants).

  --self-test
      Run offline deterministic unit tests.`))

(defn main
  [& args]
  (def cli-args (array/slice args 1))
  (when (or (= (length cli-args) 0)
            (= (first cli-args) "-h")
            (= (first cli-args) "--help"))
    (print-usage)
    (os/exit 0))

  (when (= (first cli-args) "--self-test")
    (run-self-test)
    (os/exit 0))

  (def cmd (first cli-args))
  (var flake-dir ".")
  (var as-json? false)
  (var targets-csv nil)
  (var cache-raw nil)
  (var substituter-url nil)
  (var sign-key nil)
  (var pub-key nil)
  (var push-mode nil)
  (var include-kmods? true)
  (var include-sources? false)
  (var dry-run? false)
  (var manifest-path nil)
  (def positional @[])

  (var i 1)
  (while (< i (length cli-args))
    (def a (get cli-args i))
    (defn need-next [flag]
      (when (>= (+ i 1) (length cli-args))
        (eprintf "ERROR: %s requires an argument." flag)
        (os/exit 1))
      (++ i)
      (get cli-args i))
    (case a
      "--flake"           (set flake-dir (need-next a))
      "-f"                (set flake-dir (need-next a))
      "--json"            (set as-json? true)
      "--targets"         (set targets-csv (need-next a))
      "--cache"           (set cache-raw (need-next a))
      "--substituter-url" (set substituter-url (need-next a))
      "--sign-key"        (set sign-key (need-next a))
      "--public-key"      (set pub-key (need-next a))
      "--push"            (set push-mode (need-next a))
      "--no-kmods"        (set include-kmods? false)
      "--include-sources" (set include-sources? true)
      "--dry-run"         (set dry-run? true)
      "--manifest"        (set manifest-path (need-next a))
      "-h"                (do (print-usage) (os/exit 0))
      "--help"            (do (print-usage) (os/exit 0))
      (if (string/has-prefix? "-" a)
        (do (eprintf "ERROR: Unknown flag '%s'." a) (os/exit 1))
        (array/push positional a)))
    (++ i))

  (try
    (case cmd
      "recommend" (cmd-recommend flake-dir as-json?)
      "list"      (cmd-list flake-dir as-json?)
      "diff"
      (do
        (when (< (length positional) 2)
          (error "diff requires two profile arguments: `kikko-kernel diff <profile-a> <profile-b>`"))
        (cmd-diff flake-dir (get positional 0) (get positional 1) as-json?))
      "build"
      (cmd-build flake-dir targets-csv cache-raw sign-key pub-key push-mode substituter-url include-kmods? dry-run? manifest-path include-sources?)
      "build-sources"
      (cmd-build-sources flake-dir targets-csv cache-raw sign-key pub-key push-mode substituter-url dry-run? manifest-path)
      "publish-matrix"
      (cmd-publish-matrix flake-dir targets-csv cache-raw sign-key pub-key push-mode substituter-url include-kmods? dry-run? manifest-path include-sources?)
      (error (string "Unknown command '" cmd "' (run with --help).")))
    ([err]
      (eprintf "ERROR: %s" err)
      (os/exit 1))))
