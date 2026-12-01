#!/usr/bin/env janet
# resources/bin/kikko-sync-bundle.janet
# =============================================================================
# Kikko Air-Gapped Sneakernet Update Bundle CLI (`kikko-sync-bundle`)
# =============================================================================
# Stages, cryptographically verifies, and applies offline NixOS updates across
# permanently air-gapped Kikko Hosts (`system.airgap = true`) via removable USB:
#   - `export`      : Build workstation closure, `nix copy --to file://<usb>/nix-cache`,
#                     generate SHA-256 provenance manifest over every `.narinfo`,
#                     and optionally sign via `ssh-keygen -Y sign` or `minisign`.
#   - `verify`      : Fail-closed verification of manifest signature (SSH Ed25519
#                     or Minisign) + every `.narinfo` / `nix-cache-info` SHA-256.
#   - `apply`       : Runs `verify` first, imports closure offline into `/nix/store`,
#                     and activates system generation (`switch` / `boot` / `test`).
#   - `--self-test` : Deterministic offline unit test suite (run by verify.janet).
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
            (buffer/push-string buf (codepoint-to-utf8 cp1)))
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
# Process, Hashing & Path Helpers
# -----------------------------------------------------------------------------
(defn- run-capture
  [argv &named cwd stdin-data]
  (try
    (do
      (def opts @{:out :pipe :err :pipe})
      (when cwd (put opts :cd cwd))
      (when stdin-data (put opts :in :pipe))
      (def proc (os/spawn argv :p opts))
      (var out-s "")
      (var err-s "")
      (ev/gather
        (when stdin-data
          (try (:write (get proc :in) stdin-data) ([_] nil))
          (try (:close (get proc :in)) ([_] nil)))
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

(defn- sha256-file
  [path]
  (def res (run-capture ["sha256sum" path]))
  (when (not= (get res :exit-code) 0)
    (error (string "sha256sum failed for " path ": " (string/trim (get res :stderr)))))
  (first (string/split " " (string/trim (get res :stdout)))))

(defn- sha256-bytes
  [data]
  (def res (run-capture ["sha256sum"] :stdin-data data))
  (when (not= (get res :exit-code) 0)
    (error (string "sha256sum stdin failed: " (string/trim (get res :stderr)))))
  (first (string/split " " (string/trim (get res :stdout)))))

(defn- nix-bin []
  (or (os/getenv "KIKKO_NIX_BIN") "nix"))

(defn- utc-timestamp
  []
  (def d (os/date nil false))
  (string/format "%04d-%02d-%02dT%02d:%02d:%02dZ"
                 (get d :year) (+ (get d :month) 1) (+ (get d :month-day) 1)
                 (get d :hours) (get d :minutes) (get d :seconds)))

# -----------------------------------------------------------------------------
# Bundle Digest Computation & Fail-Closed Verification
# -----------------------------------------------------------------------------
(defn compute-cache-digests
  "Hash `nix-cache-info`, every `.narinfo` file, and every `nar/*` payload inside
  `cache-dir`, returning `{:files {relPath -> sha256}, :cacheTreeSha256 sha256}`."
  [cache-dir]
  (when (not (dir-exists? cache-dir))
    (error (string "Binary cache directory not found: " cache-dir)))
  (def info-path (string cache-dir "/nix-cache-info"))
  (when (not (file-exists? info-path))
    (error (string "Missing nix-cache-info in bundle cache: " info-path)))
  (def entries (sorted (os/dir cache-dir)))
  (def digests @{})
  (def summary-buf @"")
  (var narinfo-count 0)
  (each ent entries
    (when (or (= ent "nix-cache-info") (string/has-suffix? ".narinfo" ent))
      (def full (string cache-dir "/" ent))
      (when (file-exists? full)
        (def h (sha256-file full))
        (put digests ent h)
        (when (string/has-suffix? ".narinfo" ent)
          (++ narinfo-count))
        (buffer/push-string summary-buf h "  " ent "\n"))))
  (def nar-dir (string cache-dir "/nar"))
  (when (dir-exists? nar-dir)
    (each nent (sorted (os/dir nar-dir))
      (def rel (string "nar/" nent))
      (def full (string nar-dir "/" nent))
      (when (file-exists? full)
        (def h (sha256-file full))
        (put digests rel h)
        (buffer/push-string summary-buf h "  " rel "\n"))))
  (when (= narinfo-count 0)
    (error (string "Bundle cache '" cache-dir "' contains no .narinfo entries.")))
  {:files digests
   :cacheTreeSha256 (sha256-bytes (string summary-buf))})

(defn build-bundle-manifest
  "Assemble a canonical JSON-serializable sneakernet bundle manifest table."
  [&named toplevel-path flake-lock-sha git-head closure-count digests]
  {:schemaVersion 1
   :createdAtUtc (utc-timestamp)
   :toplevelStorePath toplevel-path
   :flakeLockSha256 (or flake-lock-sha "absent")
   :gitHead (or git-head "untracked")
   :closurePathCount closure-count
   :cacheTreeSha256 (get digests :cacheTreeSha256)
   :narinfoDigests (get digests :files)})

(defn verify-bundle-dir
  "Fail-closed verification of a staged sneakernet bundle at `src-dir`.
  Verifies optional/required SSH Ed25519 or Minisign signature plus every
  `.narinfo` and `nix-cache-info` SHA-256 digest against the manifest."
  [src-dir &named allowed-signers signer-identity minisign-pub require-sig?]
  (def abs-src (abs-path src-dir))
  (def manifest-path (string abs-src "/kikko-bundle-manifest.json"))
  (def cache-dir (string abs-src "/nix-cache"))
  (when (not (file-exists? manifest-path))
    (error (string "Manifest missing: " manifest-path)))
  (def raw-manifest (slurp manifest-path))
  (def manifest (json-decode raw-manifest))
  (when (not= (get manifest "schemaVersion") 1)
    (error (string "Unsupported bundle manifest schemaVersion: " (get manifest "schemaVersion"))))
  (def toplevel (get manifest "toplevelStorePath"))
  (when (or (not (string? toplevel)) (not (string/has-prefix? "/nix/store/" toplevel)))
    (error (string "Invalid toplevelStorePath in manifest: " toplevel)))

  # 1. Optional or required cryptographic signature verification
  (var sig-verified false)
  (def ssh-sig-path (string manifest-path ".sig"))
  (def mini-sig-path (string manifest-path ".minisig"))

  (when (and allowed-signers (not= allowed-signers ""))
    (when (not (file-exists? ssh-sig-path))
      (error (string "SSH signature file missing: " ssh-sig-path)))
    (def id (or signer-identity "kikko-bundle-signer"))
    (def vres (run-capture ["ssh-keygen" "-Y" "verify"
                            "-f" allowed-signers
                            "-I" id
                            "-n" "kikko-sync-bundle"
                            "-s" ssh-sig-path]
                           :stdin-data raw-manifest))
    (when (not= (get vres :exit-code) 0)
      (error (string "SSH signature verification FAILED:\n" (string/trim (get vres :stderr)))))
    (set sig-verified true))

  (when (and minisign-pub (not= minisign-pub ""))
    (when (not (file-exists? mini-sig-path))
      (error (string "Minisign signature file missing: " mini-sig-path)))
    (def mres (run-capture ["minisign" "-Vm" manifest-path "-p" minisign-pub]))
    (when (not= (get mres :exit-code) 0)
      (error (string "Minisign signature verification FAILED:\n" (string/trim (get mres :stderr)))))
    (set sig-verified true))

  (when (and require-sig? (not sig-verified))
    (error "Bundle signature required (--require-sig), but neither --allowed-signers nor --minisign-pub verified a signature."))

  # 2. Full SHA-256 verification across nix-cache-info and all .narinfo entries
  (def actual (compute-cache-digests cache-dir))
  (def expected-files (or (get manifest "narinfoDigests") @{}))
  (def actual-files (get actual :files))
  (eachk k expected-files
    (def exp-h (get expected-files k))
    (def act-h (get actual-files k))
    (when (nil? act-h)
      (error (string "TAMPER/CORRUPTION: Missing file in nix-cache: " k)))
    (when (not= exp-h act-h)
      (error (string "TAMPER/CORRUPTION: SHA-256 mismatch for " k " (expected " exp-h ", got " act-h ")"))))
  (eachk k actual-files
    (when (not (has-key? expected-files k))
      (error (string "TAMPER/CORRUPTION: Unlisted extra file in nix-cache: " k))))
  (when (not= (get manifest "cacheTreeSha256") (get actual :cacheTreeSha256))
    (error (string "TAMPER/CORRUPTION: Aggregate cacheTreeSha256 mismatch (expected "
                   (get manifest "cacheTreeSha256") ", got " (get actual :cacheTreeSha256) ")")))
  {:manifest manifest
   :sigVerified sig-verified
   :checkedFileCount (length (keys actual-files))
   :cacheDir cache-dir})

# -----------------------------------------------------------------------------
# Subcommand Handlers
# -----------------------------------------------------------------------------
(defn- cmd-export
  [flake-dir dest-dir attr nix-sign-key ssh-sign-key minisign-key dry-run?]
  (when (or (nil? dest-dir) (= dest-dir ""))
    (error "export requires --dest <usb-bundle-dir>"))
  (def abs-flake (abs-path flake-dir))
  (def abs-dest (abs-path dest-dir))
  (def cache-dir (string abs-dest "/nix-cache"))
  (def target-attr (or attr "nixosConfigurations.workstation.config.system.build.toplevel"))
  (def flake-ref (string "path:" abs-flake "#" target-attr))

  (def build-argv [(nix-bin) "--extra-experimental-features" "nix-command flakes"
                   "build" "--no-link" "--print-out-paths" flake-ref])
  (def copy-uri
    (if (and nix-sign-key (not= nix-sign-key ""))
      (string "file://" cache-dir "?compression=zstd&secret-key=" nix-sign-key)
      (string "file://" cache-dir "?compression=zstd")))

  (when dry-run?
    (printf "[DRY-RUN] %s" (string/join build-argv " "))
    (printf "[DRY-RUN] %s --extra-experimental-features 'nix-command flakes' copy --to '%s' <toplevel>" (nix-bin) copy-uri)
    (printf "[DRY-RUN] Write manifest: %s/kikko-bundle-manifest.json" abs-dest)
    (when ssh-sign-key
      (printf "[DRY-RUN] ssh-keygen -Y sign -f %s -n kikko-sync-bundle %s/kikko-bundle-manifest.json" ssh-sign-key abs-dest))
    (when minisign-key
      (printf "[DRY-RUN] minisign -Sm %s/kikko-bundle-manifest.json -s %s" abs-dest minisign-key))
    (break))

  (ensure-dir abs-dest)
  (ensure-dir cache-dir)
  (printf "==> [1/4] Building %s ..." target-attr)
  (def bres (run-capture build-argv))
  (when (not= (get bres :exit-code) 0)
    (error (string "nix build failed:\n" (string/trim (get bres :stderr)))))
  (def toplevel (string/trim (last (filter |(not= (string/trim $) "") (string/split "\n" (get bres :stdout))))))
  (when (not (string/has-prefix? "/nix/store/" toplevel))
    (error (string "Unexpected toplevel store path: " toplevel)))

  (def pinfo (run-capture [(nix-bin) "--extra-experimental-features" "nix-command flakes"
                           "path-info" "--recursive" toplevel]))
  (def closure-count
    (if (= (get pinfo :exit-code) 0)
      (length (filter |(not= (string/trim $) "") (string/split "\n" (get pinfo :stdout))))
      0))

  (printf "==> [2/4] Copying %d closure path(s) to %s ..." closure-count copy-uri)
  (def crc (run-passthrough [(nix-bin) "--extra-experimental-features" "nix-command flakes"
                             "copy" "--to" copy-uri toplevel]))
  (when (not= crc 0)
    (error (string "nix copy failed with status " crc)))

  (printf "==> [3/4] Computing SHA-256 provenance manifest over %s ..." cache-dir)
  (def digests (compute-cache-digests cache-dir))
  (def lock-path (string abs-flake "/flake.lock"))
  (def lock-sha (if (file-exists? lock-path) (sha256-file lock-path) "absent"))
  (def gres (run-capture ["git" "-C" abs-flake "rev-parse" "HEAD"]))
  (def git-head (if (= (get gres :exit-code) 0) (string/trim (get gres :stdout)) "untracked"))

  (def manifest
    (build-bundle-manifest
      :toplevel-path toplevel
      :flake-lock-sha lock-sha
      :git-head git-head
      :closure-count closure-count
      :digests digests))
  (def manifest-path (string abs-dest "/kikko-bundle-manifest.json"))
  (spit manifest-path (string (json-encode manifest) "\n"))

  (when (and ssh-sign-key (not= ssh-sign-key ""))
    (printf "==> [4/4] Signing manifest with SSH Ed25519 key %s ..." ssh-sign-key)
    (def src (run-passthrough ["ssh-keygen" "-Y" "sign" "-f" ssh-sign-key "-n" "kikko-sync-bundle" manifest-path]))
    (when (not= src 0) (error (string "ssh-keygen -Y sign failed with status " src))))

  (when (and minisign-key (not= minisign-key ""))
    (printf "==> [4/4] Signing manifest with Minisign key %s ..." minisign-key)
    (def mrc (run-passthrough ["minisign" "-Sm" manifest-path "-s" minisign-key]))
    (when (not= mrc 0) (error (string "minisign failed with status " mrc))))

  (printf "\n[OK] Exported air-gap bundle to %s" abs-dest)
  (printf "     Toplevel   : %s" toplevel)
  (printf "     Narinfos   : %d verified SHA-256 digests" (length (keys (get digests :files))))
  (printf "     Tree SHA256: %s" (get digests :cacheTreeSha256))
  (printf "\nOn the air-gapped Kikko Host, run:")
  (printf "  doas/sudo kikko-sync-bundle apply --src %s%s"
          abs-dest
          (if ssh-sign-key " --allowed-signers /etc/kikko/bundle-signers --require-sig" "")))

(defn- cmd-verify
  [src-dir allowed-signers signer-identity minisign-pub require-sig?]
  (when (or (nil? src-dir) (= src-dir ""))
    (error "verify requires --src <usb-bundle-dir>"))
  (def res (verify-bundle-dir src-dir
                              :allowed-signers allowed-signers
                              :signer-identity signer-identity
                              :minisign-pub minisign-pub
                              :require-sig? require-sig?))
  (def m (get res :manifest))
  (printf "[PASS] Bundle provenance verified cleanly: %s" (abs-path src-dir))
  (printf "       Toplevel    : %s" (get m "toplevelStorePath"))
  (printf "       Flake lock  : %s" (get m "flakeLockSha256"))
  (printf "       Git HEAD    : %s" (get m "gitHead"))
  (printf "       Files hashed: %d (tree SHA-256: %s)" (get res :checkedFileCount) (get m "cacheTreeSha256"))
  (printf "       Signature   : %s" (if (get res :sigVerified) "VERIFIED" "unsigned/not-checked")))

(defn- cmd-apply
  [src-dir &named allowed-signers signer-identity minisign-pub allow-unsigned? trusted-pub-key action no-activate? dry-run?]
  (default action "switch")
  (when (or (nil? src-dir) (= src-dir ""))
    (error "apply requires --src <usb-bundle-dir>"))
  (when (not (find |(= $ action) ["switch" "boot" "test" "dry-activate"]))
    (error (string "Invalid --action '" action "' (expected switch, boot, test, or dry-activate).")))
  # Fail closed by default on apply: require verified SSH/Minisign manifest signature
  # unless the operator explicitly acknowledges unsigned import via --allow-unsigned.
  (def res (verify-bundle-dir src-dir
                              :allowed-signers allowed-signers
                              :signer-identity signer-identity
                              :minisign-pub minisign-pub
                              :require-sig? (not allow-unsigned?)))
  (def toplevel (get (get res :manifest) "toplevelStorePath"))
  (def cache-uri (string "file://" (get res :cacheDir)))
  (def copy-argv @[(nix-bin) "--extra-experimental-features" "nix-command flakes"
                   "copy" "--offline"])
  (if (and trusted-pub-key (not= trusted-pub-key ""))
    (array/concat copy-argv ["--option" "extra-trusted-public-keys" trusted-pub-key])
    (array/push copy-argv "--no-check-sigs"))
  (array/concat copy-argv ["--from" cache-uri toplevel])
  (def mutates-profile? (or (= action "switch") (= action "boot")))
  (if dry-run?
    (do
      (printf "[DRY-RUN] Verified bundle (%d files, sig=%s)."
              (get res :checkedFileCount)
              (if (get res :sigVerified) "VERIFIED" "explicitly-unsigned"))
      (printf "[DRY-RUN] %s" (string/join copy-argv " "))
      (when (not no-activate?)
        (when mutates-profile?
          (printf "[DRY-RUN] nix-env -p /nix/var/nix/profiles/system --set %s" toplevel))
        (printf "[DRY-RUN] %s/bin/switch-to-configuration %s" toplevel action)))
    (do
      (printf "==> [1/2] Importing verified closure offline from %s ..." cache-uri)
      (def crc (run-passthrough copy-argv))
      (when (not= crc 0) (error (string "Offline nix copy failed with status " crc)))
      (if no-activate?
        (printf "[OK] Closure imported into /nix/store (--no-activate): %s" toplevel)
        (do
          (printf "==> [2/2] Activating system generation (%s) ..." action)
          (when mutates-profile?
            (def prc (run-passthrough ["nix-env" "-p" "/nix/var/nix/profiles/system" "--set" toplevel]))
            (when (not= prc 0) (error (string "nix-env profile update failed with status " prc))))
          (def arc (run-passthrough [(string toplevel "/bin/switch-to-configuration") action]))
          (when (not= arc 0) (error (string "switch-to-configuration failed with status " arc)))
          (printf "[OK] Air-gapped Host updated cleanly to %s (%s)." toplevel action))))))

# -----------------------------------------------------------------------------
# Deterministic Offline Self-Test Suite (wired into scripts/verify.janet)
# -----------------------------------------------------------------------------
(defn- rm-rf-simple
  [dir]
  (when (dir-exists? dir)
    (each ent (os/dir dir)
      (def p (string dir "/" ent))
      (if (dir-exists? p)
        (rm-rf-simple p)
        (try (os/rm p) ([_] nil))))
    (try (os/rmdir dir) ([_] nil))))

(defn- run-self-test
  []
  (def tmp-dir (string "/tmp/kikko-sync-bundle-selftest-" (os/getpid)))
  (def cache-dir (string tmp-dir "/nix-cache"))
  (rm-rf-simple tmp-dir)
  (defer (rm-rf-simple tmp-dir)
    (ensure-dir cache-dir)
    (spit (string cache-dir "/nix-cache-info") "StoreDir: /nix/store\nWantMassQuery: 1\nPriority: 10\n")
    (spit (string cache-dir "/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo")
          "StorePath: /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-kikko\nURL: nar/aaa.nar.zst\n")
    (def digests (compute-cache-digests cache-dir))
    (def manifest
      (build-bundle-manifest
        :toplevel-path "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-kikko"
        :flake-lock-sha "deadbeef"
        :git-head "1234567"
        :closure-count 1
        :digests digests))
    (spit (string tmp-dir "/kikko-bundle-manifest.json") (string (json-encode manifest) "\n"))

    # 1. Valid bundle verifies cleanly
    (def ok-res (verify-bundle-dir tmp-dir))
    (assert (= (get ok-res :checkedFileCount) 2) "expected 2 verified cache metadata files")

    # 2. Missing signature fails closed under --require-sig AND default cmd-apply
    (var sig-failed false)
    (try
      (verify-bundle-dir tmp-dir :require-sig? true)
      ([_] (set sig-failed true)))
    (assert sig-failed "expected --require-sig without signature to fail closed")

    (var apply-unsigned-failed false)
    (try
      (cmd-apply tmp-dir :action "test" :dry-run? true)
      ([_] (set apply-unsigned-failed true)))
    (assert apply-unsigned-failed "expected default cmd-apply without signature or --allow-unsigned to fail closed")

    # 3. Single-byte tamper in nar/ payload fails closed
    (def nar-dir (string cache-dir "/nar"))
    (ensure-dir nar-dir)
    (spit (string nar-dir "/payload.nar.zst") "legit-nar-bytes")
    (def digests2 (compute-cache-digests cache-dir))
    (def manifest2 (build-bundle-manifest
                     :toplevel-path "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-kikko"
                     :flake-lock-sha "deadbeef"
                     :git-head "cafebabe"
                     :closure-count 1
                     :digests digests2))
    (spit (string tmp-dir "/kikko-bundle-manifest.json") (string (json-encode manifest2) "\n"))
    (def v2 (verify-bundle-dir tmp-dir))
    (assert (= (get v2 :checkedFileCount) 3) "expected nix-cache-info + narinfo + nar payload checked")
    (spit (string nar-dir "/payload.nar.zst") "tampered-nar-bytes")
    (var nar-tamper-failed false)
    (try
      (verify-bundle-dir tmp-dir)
      ([err]
        (when (truthy? (string/find "TAMPER/CORRUPTION" (string err)))
          (set nar-tamper-failed true))))
    (assert nar-tamper-failed "expected mutated nar/ payload to fail closed with TAMPER/CORRUPTION")

    # 4. Single-byte tamper in .narinfo fails closed
    (spit (string cache-dir "/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo")
          "StorePath: /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-kikko\nURL: nar/TAMPERED.nar.zst\n")
    (var tamper-failed false)
    (try
      (verify-bundle-dir tmp-dir)
      ([err]
        (when (truthy? (string/find "TAMPER/CORRUPTION" (string err)))
          (set tamper-failed true))))
    (assert tamper-failed "expected mutated .narinfo to fail closed with TAMPER/CORRUPTION"))

  (print "[PASS] kikko-sync-bundle --self-test: manifest digest, fail-closed apply, and tamper-detection checks passed."))

# -----------------------------------------------------------------------------
# Usage & CLI Entrypoint
# -----------------------------------------------------------------------------
(defn- print-usage
  []
  (print `Usage: kikko-sync-bundle <command> [OPTIONS]

Commands:
  export --dest <usb-dir> [--flake <dir>] [--attr <flake-attr>]
         [--sign-key <nix-secret-key>] [--ssh-sign-key <ed25519-key>]
         [--minisign-key <key>] [--dry-run]
      Build a Kikko system closure, export to file://<usb-dir>/nix-cache,
      write SHA-256 provenance manifest, and optionally sign the manifest.

  verify --src <usb-dir> [--allowed-signers <file>] [--signer-identity <id>]
         [--minisign-pub <file>] [--require-sig]
      Verify bundle signature and every .narinfo / nix-cache-info SHA-256.

  apply  --src <usb-dir> [--allowed-signers <file>] [--signer-identity <id>]
         [--minisign-pub <file>] [--trusted-public-key <nix-key>]
         [--allow-unsigned] [--action switch|boot|test|dry-activate]
         [--no-activate] [--dry-run]
      Verify bundle signature (fail-closed unless --allow-unsigned) & SHA-256,
      import closure offline into /nix/store, and activate generation (profile
      is mutated strictly on switch/boot, never on test/dry-activate).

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
  (var dest-dir nil)
  (var src-dir nil)
  (var attr nil)
  (var nix-sign-key nil)
  (var ssh-sign-key nil)
  (var minisign-key nil)
  (var allowed-signers nil)
  (var signer-identity nil)
  (var minisign-pub nil)
  (var trusted-pub-key nil)
  (var require-sig? false)
  (var allow-unsigned? false)
  (var action "switch")
  (var no-activate? false)
  (var dry-run? false)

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
      "--flake"              (set flake-dir (need-next a))
      "-f"                   (set flake-dir (need-next a))
      "--dest"               (set dest-dir (need-next a))
      "--src"                (set src-dir (need-next a))
      "--attr"               (set attr (need-next a))
      "--sign-key"           (set nix-sign-key (need-next a))
      "--ssh-sign-key"       (set ssh-sign-key (need-next a))
      "--minisign-key"       (set minisign-key (need-next a))
      "--allowed-signers"    (set allowed-signers (need-next a))
      "--signer-identity"    (set signer-identity (need-next a))
      "--minisign-pub"       (set minisign-pub (need-next a))
      "--trusted-public-key" (set trusted-pub-key (need-next a))
      "--require-sig"        (set require-sig? true)
      "--allow-unsigned"     (set allow-unsigned? true)
      "--action"             (set action (need-next a))
      "--no-activate"        (set no-activate? true)
      "--dry-run"            (set dry-run? true)
      "-h"                   (do (print-usage) (os/exit 0))
      "--help"               (do (print-usage) (os/exit 0))
      (do (eprintf "ERROR: Unknown option '%s'." a) (os/exit 1)))
    (++ i))

  (try
    (case cmd
      "export" (cmd-export flake-dir dest-dir attr nix-sign-key ssh-sign-key minisign-key dry-run?)
      "verify" (cmd-verify src-dir allowed-signers signer-identity minisign-pub require-sig?)
      "apply"  (cmd-apply src-dir
                          :allowed-signers allowed-signers
                          :signer-identity signer-identity
                          :minisign-pub minisign-pub
                          :allow-unsigned? allow-unsigned?
                          :trusted-pub-key trusted-pub-key
                          :action action
                          :no-activate? no-activate?
                          :dry-run? dry-run?)
      (error (string "Unknown command '" cmd "' (run with --help).")))
    ([err]
      (eprintf "ERROR: %s" err)
      (os/exit 1))))
