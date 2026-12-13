# scripts/lib/policy.janet
# =============================================================================
# Shared Security Policy, Sandboxed Nix AST Validation & Stock-CLI Primitives
# =============================================================================
# Imported by BOTH:
#   - scripts/kikko-plan.janet  (Primary Option B Stage-1 planner & verify gate)
#   - scripts/kikko-brick.janet (Paranoid brick-catalog fallback CLI)
# Keeping these invariants in one module eliminates control-plane drift.
# =============================================================================

(import ./common :as common)
(import ./json :as json)

(defn lexical-abs-path
  "Resolve `p` lexically against `(os/cwd)` collapsing `.` and `..` without following symlinks."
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

(defn reject-symlink-ancestors
  "Resolve `p` lexically to an absolute path and verify NO existing ancestor or target component is a symlink."
  [p &opt label]
  (def lbl (or label "path"))
  (def abs (lexical-abs-path p))
  (var cur "")
  (each part (string/split "/" abs)
    (when (> (length part) 0)
      (set cur (string cur "/" part))
      (when-let [st (os/lstat cur)]
        (when (= (get st :mode) :link)
          (error (string "refusing " lbl " containing symlink component: " cur))))))
  abs)

(defn sha256-str
  "Return the lowercase 64-hex SHA-256 digest of string/buffer `s` using stock `sha256sum`."
  [s]
  (def bin (or (common/which "sha256sum") (error "sha256sum not found on PATH")))
  (def r (common/run-proc [bin] :stdin-str (string s)))
  (when (not= (get r :exit-code) 0)
    (error (string "sha256sum failed: " (get r :stderr))))
  (first (string/split " " (string/trim (get r :stdout)))))

(defn scan-regular-files-sorted
  "Recursively walk `root` rejecting symlinks & special files, returning LC_ALL=C sorted relative paths."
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

(defn build-sha256-manifest
  "Build a canonical `sha256sum -c --strict`-compatible manifest string for `rels` under `root`."
  [root rels]
  (def lines @[])
  (each rel (sort (array/slice rels))
    (def abs (common/path-join root rel))
    (array/push lines (string (sha256-str (slurp abs)) "  " rel)))
  (if (= (length lines) 0)
    ""
    (string (string/join lines "\n") "\n")))

(def- hex64-peg (peg/compile '(* (repeat 64 (+ (range "09") (range "af"))) -1)))

(defn verify-sha256-manifest
  "Verify every entry in `root`/`manifest-name` (default `SHA256SUMS`) against regular non-symlink files on disk and ensure exact coverage of `expected-rels` when provided."
  [root &opt manifest-name expected-rels]
  (def mname (or manifest-name "SHA256SUMS"))
  (def mpath (common/path-join root mname))
  (def mst (os/lstat mpath))
  (when (or (nil? mst) (not= (get mst :mode) :file))
    (error (string "missing regular manifest file: " mname)))
  (def raw (string (slurp mpath)))
  (when (string/find "\r" raw)
    (error (string mname ": CR/CRLF line endings forbidden")))
  (def seen @{})
  (var count 0)
  (each ln (string/split "\n" raw)
    (when (> (length ln) 0)
      (def sep (string/find "  " ln))
      (when (or (nil? sep) (not= sep 64))
        (error (string mname ": malformed sha256sum line: " ln)))
      (def want (string/slice ln 0 64))
      (def rel  (string/slice ln 66))
      (when (nil? (peg/match hex64-peg want))
        (error (string mname ": invalid SHA-256 hex digest for '" rel "'")))
      (when (or (= rel "") (string/has-prefix? "/" rel) (string/find ".." rel))
        (error (string mname ": invalid relative path '" rel "'")))
      (when (get seen rel)
        (error (string mname ": duplicate entry '" rel "'")))
      (put seen rel true)
      (def abs (common/path-join root rel))
      (def st (os/lstat abs))
      (when (or (nil? st) (not= (get st :mode) :file))
        (error (string mname ": target missing or not a regular file: " rel)))
      (def got (sha256-str (slurp abs)))
      (when (not= got want)
        (error (string mname ": SHA-256 mismatch for '" rel "' (expected " want ", got " got ")")))
      (++ count)))
  (when (= count 0)
    (error (string mname ": manifest is empty")))
  (when expected-rels
    (each rel expected-rels
      (when (not (get seen rel))
        (error (string mname ": file on disk is NOT covered by manifest: " rel))))
    (each rel (keys seen)
      (when (not (some |(= $ rel) expected-rels))
        (error (string mname ": manifest references unexpected file: " rel)))))
  count)

# ---------------------------------------------------------------------------
# Lexical Nix code scanner (blocks stub-differential & denylist bypasses)
# ---------------------------------------------------------------------------

(defn- ident-byte?
  [b]
  (or (and (>= b (chr "a")) (<= b (chr "z")))
      (and (>= b (chr "A")) (<= b (chr "Z")))
      (and (>= b (chr "0")) (<= b (chr "9")))
      (= b (chr "_"))
      (= b (chr "-"))))

(defn- scan-nix-code-surface
  "Lexically scan Nix source `raw-s`: forbid CR/CRLF, block comments (`/*`/`*/`), indented strings (`''`), angle paths (`<`), and string interpolation (`${`), then validate every code identifier and operator outside `#` line comments and double-quoted strings."
  [ctx raw-s forbidden-idents forbidden-ops]
  (when (string/find "\r" raw-s)
    (error (string ctx ": CR/CRLF line endings forbidden")))
  (def n (length raw-s))
  (var i 0)
  (var in-str false)
  (while (< i n)
    (def b (get raw-s i))
    (def b2 (if (< (+ i 1) n) (get raw-s (+ i 1)) 0))
    (cond
      in-str
      (cond
        (and (= b (chr "\\")) (< (+ i 1) n))
        (+= i 2)

        (and (= b (chr "$")) (= b2 (chr "{")))
        (error (string ctx ": string interpolation '${' is forbidden"))

        (= b (chr "\""))
        (do (set in-str false) (++ i))

        (++ i))

      # Line comment `# ...` — skip to newline cleanly
      (= b (chr "#"))
      (do
        (while (and (< i n) (not= (get raw-s i) (chr "\n"))) (++ i)))

      # Block comments `/*` / `*/` forbidden
      (or (and (= b (chr "/")) (= b2 (chr "*")))
          (and (= b (chr "*")) (= b2 (chr "/"))))
      (error (string ctx ": block comments /* */ are forbidden"))

      # Indented strings `''` forbidden
      (and (= b (chr "'")) (= b2 (chr "'")))
      (error (string ctx ": indented strings '' are forbidden"))

      # Angle-bracket search paths `<...>` forbidden
      (= b (chr "<"))
      (error (string ctx ": search path literal '<' is forbidden"))

      # String interpolation outside quotes
      (and (= b (chr "$")) (= b2 (chr "{")))
      (error (string ctx ": interpolation '${' is forbidden"))

      # Start of double-quoted string
      (= b (chr "\""))
      (do (set in-str true) (++ i))

      # Two-character operators
      (let [op2 (when (< (+ i 1) n) (string/slice raw-s i (+ i 2)))]
        (and op2 (get forbidden-ops op2)))
      (error (string ctx ": disallowed Nix operator '" (string/slice raw-s i (+ i 2)) "'"))

      # Single-character operators
      (get forbidden-ops (string/from-bytes b))
      (error (string ctx ": disallowed Nix operator '" (string/from-bytes b) "'"))

      # Identifier token
      (or (and (>= b (chr "a")) (<= b (chr "z")))
          (and (>= b (chr "A")) (<= b (chr "Z")))
          (= b (chr "_")))
      (do
        (def start i)
        (while (and (< i n) (ident-byte? (get raw-s i))) (++ i))
        (def tok (string/slice raw-s start i))
        (when (get forbidden-idents tok)
          (error (string ctx ": disallowed Nix identifier '" tok "'"))))

      (++ i)))
  (when in-str
    (error (string ctx ": unterminated string literal")))
  true)

(defn- assert-no-module-type-keys
  "Recursively reject any NixOS module-system `_type` attrset anywhere inside `val`."
  [ctx val]
  (cond
    (dictionary? val)
    (each [k v] (pairs val)
      (when (= k "_type")
        (error (string ctx ": raw NixOS module-system '_type' attrset is forbidden")))
      (assert-no-module-type-keys ctx v))

    (indexed? val)
    (each item val (assert-no-module-type-keys ctx item)))
  true)

(defn- check-allowed-keys
  [tbl allowed ctx]
  (when (not (dictionary? tbl))
    (error (string "hardware-configuration.nix: expected attrset for " ctx)))
  (each k (keys tbl)
    (when (not (get allowed k))
      (error (string "hardware-configuration.nix: unauthorized attribute '" ctx "." k "'")))))

(def- hw-forbidden-idents
  {"builtins" true "import" true "scopedImport" true "with" true
   "if" true "then" true "else" true "rec" true "let" true "in" true
   "assert" true "or" true "throw" true "abort" true "derivation" true
   "readFile" true "readDir" true "fetchTarball" true "fetchurl" true
   "fetchGit" true "exec" true "_type" true "mkForce" true "mkOverride" true
   "mkIf" true "mkMerge" true "mkAfter" true "mkBefore" true "mkOrder" true})

(def- hw-forbidden-ops
  {"@" true "?" true "==" true "!=" true "||" true "&&" true})

(defn validate-hardware-configuration-nix
  "Lexically scan and sandbox-evaluate (`--restrict-eval`) `hardware-configuration.nix` against a pure stub, enforcing strict subtree allowlists (eliminating stub-differential, `powerManagement.*Commands`, `boot.initrd.luks.*Commands`, and `_type` RCE bypasses)."
  [raw &opt _file-path]
  (def raw-s (string raw))
  (scan-nix-code-surface "hardware-configuration.nix" raw-s hw-forbidden-idents hw-forbidden-ops)
  # Always write the exact scanned string to a private temp file (eliminates file-path TOCTOU).
  (def tmp-p (string "/tmp/kikko-hw-val-" (common/unique-tmp-tag) ".nix"))
  (spit tmp-p raw-s)
  (defer (try (os/rm tmp-p) ([_] nil))
    (def abs-eval-p (os/realpath tmp-p))
    (def expr "let fn = import <target>; in fn { config = { hardware.enableRedistributableFirmware = false; }; lib = { mkDefault = x: x; }; pkgs = {}; modulesPath = \"/kikko-stub-modules\"; }")
    (def argv (array/concat @["nix-instantiate"] (common/nix-store-args)
                            @["--restrict-eval" "-I" (string "target=" abs-eval-p)
                              "--eval" "--strict" "--json" "-E" expr]))
    (def r (common/run-proc argv))
    (when (not= (get r :exit-code) 0)
      (error (string "hardware-configuration.nix failed sandboxed pure Nix evaluation (must be a plain nixos-generate-config module):\n" (get r :stderr))))
    (def evaluated (json/decode (get r :stdout)))
    (assert-no-module-type-keys "hardware-configuration.nix" evaluated)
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
      (when-let [emp (get b "extraModulePackages")]
        (when (or (not (indexed? emp)) (> (length emp) 0))
          (error "hardware-configuration.nix: boot.extraModulePackages must be empty")))
      (when-let [initrd (get b "initrd")]
        (check-allowed-keys initrd {"availableKernelModules" true "kernelModules" true "luks" true} "boot.initrd")
        (when-let [luks (get initrd "luks")]
          (check-allowed-keys luks {"devices" true} "boot.initrd.luks")
          (when-let [devs (get luks "devices")]
            (when (not (dictionary? devs))
              (error "hardware-configuration.nix: boot.initrd.luks.devices must be an attrset"))
            (each [dname dcfg] (pairs devs)
              (check-allowed-keys dcfg {"device" true "preLVM" true "allowDiscards" true}
                                  (string "boot.initrd.luks.devices." dname)))))))
    (when-let [fss (get evaluated "fileSystems")]
      (when (not (dictionary? fss))
        (error "hardware-configuration.nix: fileSystems must be an attrset"))
      (each [mp fs-cfg] (pairs fss)
        (check-allowed-keys fs-cfg {"device" true "fsType" true "options" true "neededForBoot" true}
                            (string "fileSystems." mp))))
    (when-let [swaps (get evaluated "swapDevices")]
      (when (not (indexed? swaps))
        (error "hardware-configuration.nix: swapDevices must be a list"))
      (each sw swaps
        (check-allowed-keys sw {"device" true} "swapDevices[]")))
    (when-let [net (get evaluated "networking")]
      (check-allowed-keys net {"useDHCP" true "interfaces" true} "networking")
      (when-let [ifaces (get net "interfaces")]
        (when (not (dictionary? ifaces))
          (error "hardware-configuration.nix: networking.interfaces must be an attrset"))
        (each [iname icfg] (pairs ifaces)
          (check-allowed-keys icfg {"useDHCP" true} (string "networking.interfaces." iname)))))
    (when-let [np (get evaluated "nixpkgs")]
      (check-allowed-keys np {"hostPlatform" true} "nixpkgs"))
    (when-let [hw (get evaluated "hardware")]
      (check-allowed-keys hw {"cpu" true "enableRedistributableFirmware" true} "hardware")
      (when-let [cpu (get hw "cpu")]
        (check-allowed-keys cpu {"intel" true "amd" true "x86" true} "hardware.cpu")
        (each [vendor vcfg] (pairs cpu)
          (check-allowed-keys vcfg {"updateMicrocode" true} (string "hardware.cpu." vendor)))))
    (when-let [pm (get evaluated "powerManagement")]
      (check-allowed-keys pm {"cpuFreqGovernor" true} "powerManagement")
      (when-let [gov (get pm "cpuFreqGovernor")]
        (when (and (not= gov :null) (not (string? gov)))
          (error "hardware-configuration.nix: powerManagement.cpuFreqGovernor must be a string or null")))))
  true)

(defn audit-git-dir
  "Audit `.git/` inside target tree: reject ANY symlink or special file inside `.git/`, any non-.sample hook, and any INI section/key capable of code execution."
  [git-dir]
  (defn check-regular-tree [abs-d rel-p]
    (each entry (sort (os/dir abs-d))
      (def child (common/path-join abs-d entry))
      (def rel (string rel-p "/" entry))
      (def st (os/lstat child))
      (when (nil? st) (error (string "cannot lstat " rel)))
      (def m (get st :mode))
      (cond
        (= m :link) (error (string "refusing symlink inside .git/: " rel))
        (= m :directory) (check-regular-tree child rel)
        (= m :file) nil
        (error (string "refusing special file (" m ") inside .git/: " rel)))))
  (check-regular-tree git-dir ".git")
  (def hooks-dir (common/path-join git-dir "hooks"))
  (when (common/dir-exists? hooks-dir)
    (each h (sort (os/dir hooks-dir))
      (when (not (string/has-suffix? ".sample" h))
        (error (string "refusing unauthorized git hook in target directory: .git/hooks/" h)))))
  (def cfg-p (common/path-join git-dir "config"))
  (when (common/file-exists? cfg-p)
    (def bad-sections ["[include" "[filter" "[alias" "[gpg" "[credential" "[protocol"])
    (def bad-keys {"fsmonitor" true "sshcommand" true "hookspath" true "askpass" true
                   "pager" true "editor" true "helper" true "external" true "textconv" true
                   "program" true "clean" true "smudge" true "process" true "driver" true
                   "gitproxy" true "alternaterefscommand" true "path" true
                   "cmd" true "uploadpack" true "receivepack" true "sendmailcmd" true
                   "tunnel" true "command" true "sequence.editor" true "core.sshcommand" true})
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

(defn parse-ack-downgrades
  "Parse `[\"<brick>:<key>=<val>\" ...]` into a lookup table `{\"<brick>:<key>\" \"<val>\"}`."
  [raw-acks]
  (def out @{})
  (each spec (or raw-acks @[])
    (when (not (string? spec))
      (error (string "ack-downgrade entry must be a string <brick>:<key>=<val>, got: " spec)))
    (def eq (string/find "=" spec))
    (when (or (nil? eq) (= eq 0))
      (error (string "--ack-downgrade requires <brick>:<key>=<val>, got: " spec)))
    (def lhs (string/trim (string/slice spec 0 eq)))
    (def rhs (string/trim (string/slice spec (+ eq 1))))
    (def colon (string/find ":" lhs))
    (when (or (nil? colon) (= colon 0) (= colon (- (length lhs) 1)))
      (error (string "--ack-downgrade requires <brick>:<key>=<val>, got: " spec)))
    (put out lhs rhs))
  out)

(defn- format-policy-val
  [v]
  (cond
    (boolean? v) (if v "true" "false")
    (number? v)  (string v)
    (string? v)  v
    (indexed? v) (json/encode v)
    (or (nil? v) (= v :null)) "null"
    (json/encode v)))

(defn- ack-matches?
  [ack-raw actual]
  (when (nil? ack-raw) (break false))
  (def s (string/trim ack-raw))
  (cond
    (boolean? actual) (= s (if actual "true" "false"))
    (number? actual)  (= s (string actual))
    (string? actual)  (or (= s actual) (= s (json/encode actual)))
    (indexed? actual) (or (= s (json/encode actual))
                          (= (string/replace-all " " "" s) (string/replace-all " " "" (json/encode actual))))
    (= s (format-policy-val actual))))

(defn- stricter-ok?
  "Allow strictly more-hardened overrides than `securityPolicy` baseline without requiring `--ack-downgrade`."
  [brick key actual]
  (cond
    (and (= brick "pam-hardening") (= key "umask") (= actual "0077")) true
    (and (= brick "pam-hardening") (= key "faillockDeny") (number? actual) (> actual 0) (<= actual 5)) true
    false))

(def- canonical-has-brick-line
  "hasBrick = name: (options ? kikko) && (options.kikko ? bricks) && (options.kikko.bricks ? ${name});")

(def- opts-forbidden-idents
  {"builtins" true "import" true "scopedImport" true "with" true
   "if" true "then" true "else" true "rec" true "assert" true "or" true
   "throw" true "abort" true "derivation" true "readFile" true "readDir" true
   "fetchTarball" true "fetchurl" true "fetchGit" true "exec" true
   "pkgs" true "modulesPath" true "options" true "_type" true
   "mkForce" true "mkOverride" true "mkDefault" true "mkIf" true
   "mkAfter" true "mkBefore" true "mkOrder" true})

(def- opts-forbidden-ops
  {"@" true "?" true "==" true "!=" true "||" true "&&" true})

(defn evaluate-kikko-options-nix
  "Lexically lock down and sandbox-evaluate (`--restrict-eval`) `kikko-options.nix` against a pure stub (forbidding branching, `options` outside the canonical `hasBrick` line, `_type`, `mkDefault`/`mkForce`, duplicate `mkMerge` leaves, and non-`config.kikko.bricks` keys)."
  [opts-path brick-camels]
  (def st (os/lstat opts-path))
  (when (or (nil? st) (not= (get st :mode) :file))
    (error (string "kikko-options.nix missing or not a regular file: " opts-path)))
  (def raw (string (slurp opts-path)))
  # Strip only the exact header `{ lib, options, ... }:` and the single canonical `hasBrick` line
  # before lexical lockdown so `options`, `?`, `&&`, and `${name}` cannot appear anywhere else.
  (var hb-count 0)
  (var hdr-count 0)
  (def filtered-lines @[])
  (each ln (string/split "\n" raw)
    (def tr (string/trim ln))
    (cond
      (= tr "{ lib, options, ... }:")
      (do
        (++ hdr-count)
        (when (> hdr-count 1) (error "kikko-options.nix: duplicate module argument header"))
        (array/push filtered-lines "{ lib, ... }:"))

      (= tr canonical-has-brick-line)
      (do
        (++ hb-count)
        (when (> hb-count 1) (error "kikko-options.nix: duplicate hasBrick definition"))
        (array/push filtered-lines "# canonical hasBrick validated"))

      (array/push filtered-lines ln)))
  (scan-nix-code-surface "kikko-options.nix" (string/join filtered-lines "\n") opts-forbidden-idents opts-forbidden-ops)

  (def tmp-p (string "/tmp/kikko-opts-val-" (common/unique-tmp-tag) ".nix"))
  (spit tmp-p raw)
  (defer (try (os/rm tmp-p) ([_] nil))
    (def abs-p (os/realpath tmp-p))
    (def camels-json (json/encode brick-camels))
    (def expr
      (string
        "{ camelsJson }:\n"
        "let\n"
        "  camels = builtins.fromJSON camelsJson;\n"
        "  stubOptions = { kikko.bricks = builtins.listToAttrs (map (c: { name = c; value = {}; }) camels); };\n"
        "  deepMergeNoDup = path: a: b:\n"
        "    if builtins.isAttrs a && builtins.isAttrs b then\n"
        "      a // (builtins.mapAttrs (k: v:\n"
        "        if a ? ${k} then deepMergeNoDup (path + \".\" + k) a.${k} v else v\n"
        "      ) b)\n"
        "    else\n"
        "      builtins.throw (\"kikko-options.nix: duplicate leaf definition in lib.mkMerge at '\" + path + \"'\");\n"
        "  stubLib = {\n"
        "    mkMerge       = builtins.foldl' (deepMergeNoDup \"config\") {};\n"
        "    optionalAttrs = cond: set: if cond then set else {};\n"
        "    optional      = cond: x: if cond then [ x ] else [];\n"
        "  };\n"
        "  sanitize = v:\n"
        "    if builtins.isFunction v then \"<fn>\"\n"
        "    else if builtins.isAttrs v then builtins.mapAttrs (_: sanitize) v\n"
        "    else if builtins.isList v then map sanitize v\n"
        "    else v;\n"
        "  fn  = import <target>;\n"
        "  res = fn { lib = stubLib; options = stubOptions; };\n"
        "  topKeys = builtins.attrNames res;\n"
        "  _checkTop = if builtins.all (k: k == \"config\") topKeys then true\n"
        "              else builtins.throw (\"kikko-options.nix: unauthorized top-level attribute(s): \" + builtins.toJSON topKeys);\n"
        "  cfg = res.config or {};\n"
        "  cfgKeys = builtins.attrNames cfg;\n"
        "  _checkCfg = if builtins.all (k: k == \"kikko\") cfgKeys then true\n"
        "              else builtins.throw (\"kikko-options.nix: unauthorized config attribute(s): \" + builtins.toJSON cfgKeys);\n"
        "  kikkoAttr = cfg.kikko or {};\n"
        "  kikkoKeys = builtins.attrNames kikkoAttr;\n"
        "  _checkKikko = if builtins.all (k: k == \"bricks\") kikkoKeys then true\n"
        "                else builtins.throw (\"kikko-options.nix: unauthorized config.kikko attribute(s): \" + builtins.toJSON kikkoKeys);\n"
        "  bricksCfg = kikkoAttr.bricks or {};\n"
        "in\n"
        "assert _checkTop && _checkCfg && _checkKikko;\n"
        "sanitize bricksCfg\n"))
    (def argv (array/concat @["nix-instantiate"] (common/nix-store-args)
                            @["--restrict-eval" "-I" (string "target=" abs-p)
                              "--eval" "--strict" "--json"
                              "--argstr" "camelsJson" camels-json
                              "-E" expr]))
    (def r (common/run-proc argv))
    (when (not= (get r :exit-code) 0)
      (error (string "kikko-options.nix failed sandboxed pure Nix policy evaluation:\n" (get r :stderr))))
    (def parsed (json/decode (get r :stdout)))
    (assert-no-module-type-keys "kikko-options.nix" parsed)
    parsed))

(defn enforce-options-security-policy
  "Verify resolved `kikko-options.nix` brick settings (including `vmAppGuests.apps.*` per-app invariants) against `catalog.bootstrapContract.securityPolicy`. Fails closed unless weakened knobs are explicitly accepted in `ack-map`."
  [catalog selected-bricks resolved-bricks-opts ack-map]
  (def pol (or (get-in catalog ["bootstrapContract" "securityPolicy"]) {}))
  (def accepted @[])
  (defn check-knob [brick key expected actual]
    (when (and (not (deep= actual expected))
               (not (stricter-ok? brick key actual)))
      (def ack-key (string brick ":" key))
      (def ack-val (get ack-map ack-key))
      (if (ack-matches? ack-val actual)
        (array/push accepted (string ack-key "=" (format-policy-val actual)))
        (error (string "securityPolicy downgrade rejected for '" ack-key
                       "' (policy requires " (format-policy-val expected)
                       ", got " (format-policy-val actual)
                       "); pass --ack-downgrade " ack-key "=" (format-policy-val actual)
                       " (or include in spec.ackDowngrades) to explicitly accept")))))

  # 1. All 15 bricks top-level policy knobs
  (each b (sort (array/slice selected-bricks))
    (when-let [bpol (get pol b)]
      (def root (get-in catalog ["bricks" b "optionRoot"]))
      (def camel (last (string/split "." root)))
      (def bcfg (or (get resolved-bricks-opts camel) {}))
      (each k (sort (keys bpol))
        (when (has-key? bcfg k)
          (check-knob b k (get bpol k) (get bcfg k))))))

  # 2. Per-app isolation policy under vmAppGuests.apps.<name>
  (when-let [app-cfg (get-in resolved-bricks-opts ["vmAppGuests" "apps"])]
    (when (not (dictionary? app-cfg))
      (error "kikko-options.nix: vmAppGuests.apps must be an attrset"))
    (def cat-apps (or (get-in catalog ["isolation" "containedApps"]) {}))
    (each aname (sort (keys app-cfg))
      (def a (get app-cfg aname))
      (def ca (get cat-apps aname))
      (when (has-key? a "clipboardMode")
        (check-knob "vm-app-guests" (string "apps." aname ".clipboardMode") "explicit" (get a "clipboardMode")))
      (when (has-key? a "sharedDirReadOnly")
        (check-knob "vm-app-guests" (string "apps." aname ".sharedDirReadOnly") true (get a "sharedDirReadOnly")))
      (when (has-key? a "allowUnsafeWritableShare")
        (check-knob "vm-app-guests" (string "apps." aname ".allowUnsafeWritableShare") false (get a "allowUnsafeWritableShare")))
      (when (has-key? a "urlOpenCommand")
        (check-knob "vm-app-guests" (string "apps." aname ".urlOpenCommand") "" (get a "urlOpenCommand")))
      (when (has-key? a "extraGuestModules")
        (check-knob "vm-app-guests" (string "apps." aname ".extraGuestModules") @[] (get a "extraGuestModules")))
      (def want-unfree (if ca (truthy? (get ca "allowUnfree")) false))
      (def want-unfree-pkgs (if ca (or (get ca "allowUnfreePackages") @[]) @[]))
      (when (has-key? a "allowUnfree")
        (check-knob "vm-app-guests" (string "apps." aname ".allowUnfree") want-unfree (get a "allowUnfree")))
      (when (has-key? a "allowUnfreePackages")
        (check-knob "vm-app-guests" (string "apps." aname ".allowUnfreePackages") want-unfree-pkgs (get a "allowUnfreePackages")))))
  (sort accepted))

(defn validate-flake-lock-pins
  "Verify that `flake.lock` root inputs `nixpkgs` and `disko` match `catalog.bootstrapContract.pinnedInputs` (`rev` and `narHash`)."
  [lock-path catalog]
  (def st (os/lstat lock-path))
  (when (or (nil? st) (not= (get st :mode) :file))
    (error (string "flake.lock missing or not a regular file: " lock-path)))
  (def parsed (json/decode (slurp lock-path)))
  (def nodes (get parsed "nodes"))
  (def root-name (or (get parsed "root") "root"))
  (def root-inputs (get-in nodes [root-name "inputs"]))
  (when (not (dictionary? root-inputs))
    (error "flake.lock: missing root inputs map"))
  (def pins (or (get-in catalog ["bootstrapContract" "pinnedInputs"]) {}))
  (each inp ["nixpkgs" "disko"]
    (when-let [want (get pins inp)]
      (def node-name (get root-inputs inp))
      (when (not (string? node-name))
        (error (string "flake.lock: missing root input '" inp "'")))
      (def locked (get-in nodes [node-name "locked"]))
      (when (not (dictionary? locked))
        (error (string "flake.lock: input '" inp "' missing locked object")))
      (when (not= (get locked "rev") (get want "rev"))
        (error (string "flake.lock: input '" inp "' rev mismatch (expected " (get want "rev") ", got " (get locked "rev") ")")))
      (when (not= (get locked "narHash") (get want "narHash"))
        (error (string "flake.lock: input '" inp "' narHash mismatch")))))
  true)
