# scripts/lib/policy.janet
# =============================================================================
# Shared Security Policy, Strict Positive Nix Grammar + Sandboxed AST
# Validation, Flake-Lock Graph Pinning & Stock-CLI Integrity Primitives
# =============================================================================
# Imported by BOTH:
#   - scripts/kikko-plan.janet  (Primary Option B Stage-1 planner & verify gate)
#   - scripts/kikko-brick.janet (Paranoid brick-catalog fallback CLI)
# Keeping these invariants in one module eliminates control-plane drift.
# =============================================================================

(import ./common :as common)
(import ./json :as json)

(defn refuse-root!
  "Unconditionally refuse to run as root (effective UID 0 or real UID 0), following Arch's `makepkg` and Void's `xbps-src` fail-safe contract (zero `--allow-root` escape hatch)."
  [tool-name]
  (def euid-r (common/run-proc ["id" "-u"]))
  (def ruid-r (common/run-proc ["id" "-ru"]))
  (when (or (not= (get euid-r :exit-code) 0) (not= (get ruid-r :exit-code) 0))
    (error (string tool-name ": failed to determine UID via 'id' (fail-closed)")))
  (def euid (string/trim (get euid-r :stdout)))
  (def ruid (string/trim (get ruid-r :stdout)))
  (when (or (= euid "0") (= ruid "0"))
    (error (string tool-name
                   " refuses to run as root (UID/EUID 0; no --allow-root override, following Arch makepkg & Void xbps-src). "
                   "Drop privileges first, e.g.: runuser -u nixos -- janet ./scripts/" tool-name ".janet ..."))))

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

(defn- make-private-tmp-dir
  "Create an atomic `0700` private temporary directory via `mktemp -d`."
  [prefix]
  (def mk (or (common/which "mktemp") (error "mktemp not found on PATH")))
  (def r (common/run-proc [mk "-d" (string "/tmp/" prefix ".XXXXXX")]))
  (when (not= (get r :exit-code) 0)
    (error (string "mktemp -d failed: " (get r :stderr))))
  (def d (string/trim (get r :stdout)))
  (os/chmod d 8r700)
  d)

(defn- rm-rf-simple
  [p]
  (when-let [st (os/lstat p)]
    (if (= (get st :mode) :directory)
      (do
        (each e (os/dir p) (rm-rf-simple (common/path-join p e)))
        (os/rmdir p))
      (os/rm p))))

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

(defn- assert-no-symlink-rel-path
  "Verify every intermediate path component of `rel` inside `root` is a non-symlink directory and the leaf is a regular file."
  [root rel mname]
  (def parts (string/split "/" rel))
  (var cur root)
  (for i 0 (length parts)
    (def seg (get parts i))
    (when (or (= seg "") (= seg ".") (= seg ".."))
      (error (string mname ": invalid path segment in '" rel "'")))
    (set cur (common/path-join cur seg))
    (def st (os/lstat cur))
    (when (nil? st)
      (error (string mname ": target missing: " rel)))
    (def last? (= i (- (length parts) 1)))
    (if last?
      (when (not= (get st :mode) :file)
        (error (string mname ": target is not a regular file: " rel)))
      (when (not= (get st :mode) :directory)
        (error (string mname ": intermediate path component is not a real directory: " rel)))))
  cur)

(defn verify-sha256-manifest
  "Verify every entry in `root`/`manifest-name` (default `SHA256SUMS`) strictly (matching GNU `sha256sum -c --strict`: zero blank lines, zero symlinks in any component, regular files only) and ensure exact coverage of `expected-rels` when provided."
  [root &opt manifest-name expected-rels]
  (def mname (or manifest-name "SHA256SUMS"))
  (def mpath (common/path-join root mname))
  (def mst (os/lstat mpath))
  (when (or (nil? mst) (not= (get mst :mode) :file))
    (error (string "missing regular manifest file: " mname)))
  (def raw (string (slurp mpath)))
  (when (string/find "\r" raw)
    (error (string mname ": CR/CRLF line endings forbidden")))
  (when (= (length raw) 0)
    (error (string mname ": manifest is empty")))
  # Strip exactly one trailing newline if present; any remaining empty line fails closed (matches sha256sum -c --strict).
  (def body (if (string/has-suffix? "\n" raw) (string/slice raw 0 (- (length raw) 1)) raw))
  (when (= (length body) 0)
    (error (string mname ": manifest is empty")))
  (def seen @{})
  (var count 0)
  (each ln (string/split "\n" body)
    (when (= (length ln) 0)
      (error (string mname ": blank line forbidden (sha256sum -c --strict)")))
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
    (def abs (assert-no-symlink-rel-path root rel mname))
    (def got (sha256-str (slurp abs)))
    (when (not= got want)
      (error (string mname ": SHA-256 mismatch for '" rel "' (expected " want ", got " got ")")))
    (++ count))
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
# Strict Positive Nix-Subset Tokenizer & Recursive-Descent Grammars
# ---------------------------------------------------------------------------
# Eliminates ALL stub-differential RCE vectors (`//`, `!`, `?`, `==`, `&&`,
# `__functor`, `_type`, `lib.id`, `lib.mkDefault <attrs>`, `lib.mkIf`,
# quoted attr selection `."mkIf"`, arbitrary lambdas) structurally BEFORE
# `--restrict-eval` ever executes.

(defn- ws-byte? [b] (or (= b 32) (= b 9) (= b 10)))
(defn- digit-byte? [b] (and (>= b (chr "0")) (<= b (chr "9"))))
(defn- ident-start-byte? [b]
  (or (and (>= b (chr "a")) (<= b (chr "z")))
      (and (>= b (chr "A")) (<= b (chr "Z")))
      (= b (chr "_"))))
(defn- ident-cont-byte? [b]
  (or (ident-start-byte? b) (digit-byte? b) (= b (chr "-"))))

(defn- tokenize-nix-subset
  "Strictly tokenize the allowed declarative Nix subset for `hardware-configuration.nix` and `kikko-options.nix`. Rejects CR, `/*`, `''`, `<`, `${`, `//`, `!`, `?`, `@`, `==`, `!=`, `&&`, `||`, `++`, and any unknown punctuation."
  [ctx raw-s]
  (when (string/find "\r" raw-s)
    (error (string ctx ": CR/CRLF line endings forbidden")))
  (def n (length raw-s))
  (def toks @[])
  (var i 0)
  (while (< i n)
    (def b (get raw-s i))
    (def b2 (if (< (+ i 1) n) (get raw-s (+ i 1)) 0))
    (def b3 (if (< (+ i 2) n) (get raw-s (+ i 2)) 0))
    (cond
      (ws-byte? b)
      (++ i)

      # Line comment `# ...`
      (= b (chr "#"))
      (while (and (< i n) (not= (get raw-s i) 10)) (++ i))

      # Ellipsis `...`
      (and (= b (chr ".")) (= b2 (chr ".")) (= b3 (chr ".")))
      (do (array/push toks {:t :ellipsis :v "..."}) (+= i 3))

      # Single-char structural punctuation ONLY (note: `/`, `!`, `?`, `@`, `<`, `>`, `&`, `|`, `*`, `'` are ALL rejected!)
      (= b (chr "{")) (do (array/push toks {:t :lbrace :v "{"}) (++ i))
      (= b (chr "}")) (do (array/push toks {:t :rbrace :v "}"}) (++ i))
      (= b (chr "[")) (do (array/push toks {:t :lbrack :v "["}) (++ i))
      (= b (chr "]")) (do (array/push toks {:t :rbrack :v "]"}) (++ i))
      (= b (chr "(")) (do (array/push toks {:t :lparen :v "("}) (++ i))
      (= b (chr ")")) (do (array/push toks {:t :rparen :v ")"}) (++ i))
      (= b (chr ";")) (do (array/push toks {:t :semi   :v ";"}) (++ i))
      (= b (chr ":")) (do (array/push toks {:t :colon  :v ":"}) (++ i))
      (= b (chr ",")) (do (array/push toks {:t :comma  :v ","}) (++ i))
      (= b (chr ".")) (do (array/push toks {:t :dot    :v "."}) (++ i))

      # `=` (reject `==`)
      (= b (chr "="))
      (if (= b2 (chr "="))
        (error (string ctx ": disallowed operator '=='"))
        (do (array/push toks {:t :eq :v "="}) (++ i)))

      # `+` (reject `++`)
      (= b (chr "+"))
      (if (= b2 (chr "+"))
        (error (string ctx ": disallowed operator '++'"))
        (do (array/push toks {:t :plus :v "+"}) (++ i)))

      # Double-quoted plain string (forbids `${` interpolation)
      (= b (chr "\""))
      (do
        (++ i)
        (def sb @"")
        (var closed false)
        (while (< i n)
          (def cb (get raw-s i))
          (def cb2 (if (< (+ i 1) n) (get raw-s (+ i 1)) 0))
          (cond
            (and (= cb (chr "\\")) (< (+ i 1) n))
            (do
              (case cb2
                (chr "n")  (buffer/push-byte sb 10)
                (chr "r")  (buffer/push-byte sb 13)
                (chr "t")  (buffer/push-byte sb 9)
                (chr "\"") (buffer/push-byte sb (chr "\""))
                (chr "\\") (buffer/push-byte sb (chr "\\"))
                (chr "$")  (buffer/push-byte sb (chr "$"))
                (buffer/push-byte sb cb2))
              (+= i 2))

            (and (= cb (chr "$")) (= cb2 (chr "{")))
            (error (string ctx ": string interpolation '${' is forbidden"))

            (= cb (chr "\""))
            (do (set closed true) (++ i) (break))

            (do (buffer/push-byte sb cb) (++ i))))
        (when (not closed)
          (error (string ctx ": unterminated string literal")))
        (array/push toks {:t :str :v (string sb)}))

      # Integer literal (`[0-9]+` or `-[0-9]+`)
      (or (digit-byte? b) (and (= b (chr "-")) (digit-byte? b2)))
      (do
        (def start i)
        (when (= b (chr "-")) (++ i))
        (while (and (< i n) (digit-byte? (get raw-s i))) (++ i))
        (array/push toks {:t :int :v (string/slice raw-s start i)}))

      # Identifier
      (ident-start-byte? b)
      (do
        (def start i)
        (while (and (< i n) (ident-cont-byte? (get raw-s i))) (++ i))
        (array/push toks {:t :ident :v (string/slice raw-s start i)}))

      (error (string ctx ": disallowed character/operator '" (string/from-bytes b) "'"))))
  (array/push toks {:t :eof :v ""})
  toks)

(defn- mk-cursor [ctx toks] @{:ctx ctx :toks toks :pos 0})
(defn- cur-tok [c] (get (get c :toks) (get c :pos)))
(defn- peek-tok [c &opt off]
  (def idx (+ (get c :pos) (or off 1)))
  (def toks (get c :toks))
  (if (< idx (length toks)) (get toks idx) {:t :eof :v ""}))
(defn- next-tok [c]
  (def t (cur-tok c))
  (put c :pos (+ (get c :pos) 1))
  t)
(defn- expect-tok [c kind &opt val]
  (def t (cur-tok c))
  (when (or (not= (get t :t) kind) (and val (not= (get t :v) val)))
    (error (string (get c :ctx) ": syntax rejected — expected " (or val kind) ", got '" (get t :v) "' (" (get t :t) ")")))
  (next-tok c))

(defn- parse-module-header
  "Parse `{ <allowed-param>, ..., ... }:` module header strictly."
  [c allowed-params]
  (expect-tok c :lbrace)
  (var first? true)
  (while (not= (get (cur-tok c) :t) :rbrace)
    (when (not first?) (expect-tok c :comma))
    (set first? false)
    (def t (cur-tok c))
    (cond
      (= (get t :t) :ellipsis)
      (do
        (next-tok c)
        (when (not= (get (cur-tok c) :t) :rbrace)
          (error (string (get c :ctx) ": '...' must be last item in module argument header"))))

      (= (get t :t) :ident)
      (do
        (when (not (get allowed-params (get t :v)))
          (error (string (get c :ctx) ": unauthorized module parameter '" (get t :v) "'")))
        (next-tok c))

      (error (string (get c :ctx) ": unexpected token '" (get t :v) "' in module header"))))
  (expect-tok c :rbrace)
  (expect-tok c :colon))

(defn- parse-safe-attrpath
  "Parse `a.b.\"c\"` attribute path, forbidding `_type` and `__functor` everywhere."
  [c]
  (def segs @[])
  (defn read-seg []
    (def t (cur-tok c))
    (when (not (or (= (get t :t) :ident) (= (get t :t) :str)))
      (error (string (get c :ctx) ": expected attribute name, got '" (get t :v) "'")))
    (def v (get t :v))
    (when (or (= v "_type") (= v "__functor"))
      (error (string (get c :ctx) ": forbidden attribute key '" v "'")))
    (next-tok c)
    (array/push segs v))
  (read-seg)
  (while (= (get (cur-tok c) :t) :dot)
    (next-tok c)
    (read-seg))
  segs)

(defn- scalar-tok? [t]
  (or (= (get t :t) :str)
      (= (get t :t) :int)
      (and (= (get t :t) :ident)
           (or (= (get t :v) "true") (= (get t :v) "false") (= (get t :v) "null")))))

# --- Strict positive grammar for hardware-configuration.nix ---

(defn- parse-hw-scalar-or-fw
  [c]
  (def t (cur-tok c))
  (cond
    (scalar-tok? t)
    (next-tok c)

    (and (= (get t :t) :ident) (= (get t :v) "config"))
    (do
      (expect-tok c :ident "config")
      (expect-tok c :dot)
      (expect-tok c :ident "hardware")
      (expect-tok c :dot)
      (expect-tok c :ident "enableRedistributableFirmware"))

    (error (string (get c :ctx) ": lib.mkDefault / expression must be a plain scalar literal or config.hardware.enableRedistributableFirmware, got '" (get t :v) "'"))))

(var- parse-hw-expr nil)

(defn- parse-hw-attrset
  [c]
  (expect-tok c :lbrace)
  (while (not= (get (cur-tok c) :t) :rbrace)
    (parse-safe-attrpath c)
    (expect-tok c :eq)
    (parse-hw-expr c)
    (expect-tok c :semi))
  (expect-tok c :rbrace))

(set parse-hw-expr
  (fn [c]
    (def t (cur-tok c))
    (cond
      (scalar-tok? t)
      (next-tok c)

      (= (get t :t) :lbrack)
      (do
        (next-tok c)
        (while (not= (get (cur-tok c) :t) :rbrack)
          (parse-hw-expr c))
        (expect-tok c :rbrack))

      (= (get t :t) :lbrace)
      (parse-hw-attrset c)

      (= (get t :t) :lparen)
      (do
        (next-tok c)
        (expect-tok c :ident "modulesPath")
        (expect-tok c :plus)
        (def s (expect-tok c :str))
        (when (not= (get s :v) "/installer/scan/not-detected.nix")
          (error (string (get c :ctx) ": unauthorized modulesPath import '" (get s :v) "'")))
        (expect-tok c :rparen))

      (and (= (get t :t) :ident) (= (get t :v) "config"))
      (parse-hw-scalar-or-fw c)

      (and (= (get t :t) :ident) (= (get t :v) "lib"))
      (do
        (expect-tok c :ident "lib")
        (expect-tok c :dot)
        (expect-tok c :ident "mkDefault")
        (parse-hw-scalar-or-fw c))

      (error (string (get c :ctx) ": disallowed Nix expression starting with '" (get t :v) "'")))))

(defn- parse-hw-config-strict
  "Parse `hardware-configuration.nix` against its strict positive grammar (zero lambdas, zero `//`, zero `lib.mkDefault <attrs>`, zero `__functor`, zero `_type`, zero conditionals)."
  [raw-s]
  (def toks (tokenize-nix-subset "hardware-configuration.nix" raw-s))
  (def c (mk-cursor "hardware-configuration.nix" toks))
  (parse-module-header c {"config" true "lib" true "pkgs" true "modulesPath" true})
  (parse-hw-attrset c)
  (expect-tok c :eof)
  true)

# --- Strict positive grammar for kikko-options.nix ---

(def- canonical-has-brick-line
  "hasBrick = name: (options ? kikko) && (options.kikko ? bricks) && (options.kikko.bricks ? ${name});")

(var- parse-opt-val nil)

(defn- parse-opt-attrset
  [c let-vars]
  (expect-tok c :lbrace)
  (while (not= (get (cur-tok c) :t) :rbrace)
    (def t (cur-tok c))
    (if (and (= (get t :t) :ident) (= (get t :v) "inherit"))
      (do
        (next-tok c)
        (var n-inh 0)
        (while (not= (get (cur-tok c) :t) :semi)
          (def vtok (expect-tok c :ident))
          (when (not (get let-vars (get vtok :v)))
            (error (string (get c :ctx) ": inherit references unknown non-toggle identifier '" (get vtok :v) "'")))
          (++ n-inh))
        (when (= n-inh 0) (error (string (get c :ctx) ": empty inherit statement")))
        (expect-tok c :semi))
      (do
        (def segs (parse-safe-attrpath c))
        (expect-tok c :eq)
        (def leaf (last segs))
        (parse-opt-val c let-vars (= leaf "packages"))
        (expect-tok c :semi))))
  (expect-tok c :rbrace))

(defn- parse-pkg-selector-lambda
  "Strictly parse `p: [ p.pkgA p.sub.\"pkg.B\" ... ]` for `vmAppGuests.apps.<n>.packages` ONLY."
  [c]
  (def ptok (expect-tok c :ident))
  (def pname (get ptok :v))
  (expect-tok c :colon)
  (expect-tok c :lbrack)
  (while (not= (get (cur-tok c) :t) :rbrack)
    (expect-tok c :ident pname)
    (expect-tok c :dot)
    (let [s1 (cur-tok c)]
      (when (not (or (= (get s1 :t) :ident) (= (get s1 :t) :str)))
        (error (string (get c :ctx) ": expected package attribute name, got '" (get s1 :v) "'")))
      (next-tok c))
    (while (= (get (cur-tok c) :t) :dot)
      (next-tok c)
      (let [sk (cur-tok c)]
        (when (not (or (= (get sk :t) :ident) (= (get sk :t) :str)))
          (error (string (get c :ctx) ": expected package attribute name, got '" (get sk :v) "'")))
        (next-tok c))))
  (expect-tok c :rbrack))

(set parse-opt-val
  (fn [c let-vars allow-pkg-lambda?]
    (def t (cur-tok c))
    (def t2 (peek-tok c 1))
    (cond
      # Scalar literal
      (scalar-tok? t)
      (next-tok c)

      # `packages = p: [ p.firefox ... ];` ONLY on a `packages` leaf
      (and allow-pkg-lambda? (= (get t :t) :ident) (= (get t2 :t) :colon))
      (parse-pkg-selector-lambda c)

      # Plain list of plain values
      (= (get t :t) :lbrack)
      (do
        (next-tok c)
        (while (not= (get (cur-tok c) :t) :rbrack)
          (parse-opt-val c let-vars false))
        (expect-tok c :rbrack))

      # Nested attrset
      (= (get t :t) :lbrace)
      (parse-opt-attrset c let-vars)

      # `lib.optional <bool-or-let-var> <scalar>`
      (and (= (get t :t) :ident) (= (get t :v) "lib"))
      (do
        (expect-tok c :ident "lib")
        (expect-tok c :dot)
        (expect-tok c :ident "optional")
        (def cond-t (cur-tok c))
        (when (not (or (and (= (get cond-t :t) :ident) (or (= (get cond-t :v) "true") (= (get cond-t :v) "false") (get let-vars (get cond-t :v))))))
          (error (string (get c :ctx) ": lib.optional condition must be a bool or Day-2 toggle binding, got '" (get cond-t :v) "'")))
        (next-tok c)
        (def item-t (cur-tok c))
        (when (not (scalar-tok? item-t))
          (error (string (get c :ctx) ": lib.optional element must be a plain scalar literal, got '" (get item-t :v) "'")))
        (next-tok c))

      # Bound Day-2 toggle variable from `let` block
      (and (= (get t :t) :ident) (get let-vars (get t :v)))
      (next-tok c)

      (error (string (get c :ctx) ": disallowed expression in kikko-options.nix starting with '" (get t :v) "'")))))

(defn- parse-opt-merge-item
  [c let-vars has-hb?]
  (def t (cur-tok c))
  (cond
    (= (get t :t) :lbrace)
    (parse-opt-attrset c let-vars)

    (= (get t :t) :lparen)
    (do
      (when (not has-hb?)
        (error (string (get c :ctx) ": lib.optionalAttrs (hasBrick ...) used without canonical hasBrick definition")))
      (next-tok c)
      (expect-tok c :ident "lib")
      (expect-tok c :dot)
      (expect-tok c :ident "optionalAttrs")
      (expect-tok c :lparen)
      (expect-tok c :ident "hasBrick")
      (expect-tok c :str)
      (expect-tok c :rparen)
      (parse-opt-attrset c let-vars)
      (expect-tok c :rparen))

    (error (string (get c :ctx) ": disallowed item in lib.mkMerge starting with '" (get t :v) "'"))))

(defn- parse-kikko-options-strict
  "Parse `kikko-options.nix` against its strict positive grammar (zero `//`, zero `!`, zero `mkIf`/`mkForce`/`mkDefault`, zero arbitrary lambdas, zero `options` outside the single canonical `hasBrick` line)."
  [raw]
  (var hb-count 0)
  (def filtered-lines @[])
  (each ln (string/split "\n" raw)
    (def tr (string/trim ln))
    (if (= tr canonical-has-brick-line)
      (do
        (++ hb-count)
        (when (> hb-count 1) (error "kikko-options.nix: duplicate hasBrick definition"))
        (array/push filtered-lines "# canonical hasBrick validated"))
      (array/push filtered-lines ln)))
  (def cleaned (string/join filtered-lines "\n"))
  (def toks (tokenize-nix-subset "kikko-options.nix" cleaned))
  (def c (mk-cursor "kikko-options.nix" toks))
  (parse-module-header c {"lib" true "options" true})

  # Optional flat `let` block of plain scalar Day-2 toggles
  (def let-vars @{})
  (when (and (= (get (cur-tok c) :t) :ident) (= (get (cur-tok c) :v) "let"))
    (next-tok c)
    (while (not (and (= (get (cur-tok c) :t) :ident) (= (get (cur-tok c) :v) "in")))
      (def vtok (expect-tok c :ident))
      (def vname (get vtok :v))
      (when (or (= vname "hasBrick") (= vname "lib") (= vname "options") (= vname "config") (= vname "true") (= vname "false") (= vname "null"))
        (error (string "kikko-options.nix: reserved identifier in let block: " vname)))
      (expect-tok c :eq)
      (def val-t (cur-tok c))
      (when (not (scalar-tok? val-t))
        (error (string "kikko-options.nix: let binding '" vname "' must be a plain scalar literal, got '" (get val-t :v) "'")))
      (next-tok c)
      (expect-tok c :semi)
      (put let-vars vname true))
    (expect-tok c :ident "in"))

  # Top-level attrset `{}` or `{ config = ...; }` or `{ config.kikko.bricks... = ...; }`
  (expect-tok c :lbrace)
  (while (not= (get (cur-tok c) :t) :rbrace)
    (def segs (parse-safe-attrpath c))
    (when (not= (first segs) "config")
      (error (string "kikko-options.nix: unauthorized top-level attribute '" (string/join segs ".") "'")))
    (expect-tok c :eq)
    (if (and (= (length segs) 1)
             (= (get (cur-tok c) :t) :ident) (= (get (cur-tok c) :v) "lib"))
      (do
        (expect-tok c :ident "lib")
        (expect-tok c :dot)
        (expect-tok c :ident "mkMerge")
        (expect-tok c :lbrack)
        (while (not= (get (cur-tok c) :t) :rbrack)
          (parse-opt-merge-item c let-vars (= hb-count 1)))
        (expect-tok c :rbrack))
      (parse-opt-val c let-vars (= (last segs) "packages")))
    (expect-tok c :semi))
  (expect-tok c :rbrace)
  (expect-tok c :eof)
  true)

# ---------------------------------------------------------------------------
# Defense-in-Depth Subtree Checks & Sandboxed Pure-Nix Evaluators
# ---------------------------------------------------------------------------

(defn- assert-no-module-type-keys
  "Recursively reject any NixOS module-system `_type` or `__functor` attrset anywhere inside `val`."
  [ctx val]
  (cond
    (dictionary? val)
    (each [k v] (pairs val)
      (when (or (= k "_type") (= k "__functor"))
        (error (string ctx ": raw NixOS module-system '" k "' attrset is forbidden")))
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

(defn validate-hardware-configuration-nix
  "Enforce strict positive grammar parsing AND `--restrict-eval` sandboxed evaluation on `hardware-configuration.nix`, rejecting arbitrary `fileSystems` mounts (Disko owns filesystems), `powerManagement.*Commands`, `boot.initrd.luks.*Commands`, and all stub-differential RCE constructs."
  [raw &opt _file-path]
  (def raw-s (string raw))
  (parse-hw-config-strict raw-s)
  (def tmp-dir (make-private-tmp-dir "kikko-hw-val"))
  (defer (try (rm-rf-simple tmp-dir) ([_] nil))
    (def tmp-p (common/path-join tmp-dir "hardware-configuration.nix"))
    (spit tmp-p raw-s)
    (def abs-eval-p (os/realpath tmp-p))
    (def expr "let fn = import <target>; in fn { config = { hardware.enableRedistributableFirmware = false; }; lib = { mkDefault = x: x; }; pkgs = {}; modulesPath = \"/kikko-stub-modules\"; }")
    (def argv (array/concat @["nix-instantiate"] (common/nix-store-args)
                            @["--restrict-eval" "-I" (string "target=" abs-eval-p)
                              "--eval" "--strict" "--json" "-E" expr]))
    (def r (common/run-proc argv))
    (when (not= (get r :exit-code) 0)
      (error (string "hardware-configuration.nix failed sandboxed pure Nix evaluation:\n" (get r :stderr))))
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
    # P1-3: Disko owns all filesystems (`nixos-generate-config --no-filesystems`); reject non-empty fileSystems mounts!
    (when-let [fss (get evaluated "fileSystems")]
      (when (or (not (dictionary? fss)) (> (length (keys fss)) 0))
        (error "hardware-configuration.nix: non-empty fileSystems attrset forbidden (Disko owns filesystems; generate with --no-filesystems)")))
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

# ---------------------------------------------------------------------------
# Strict Positive Allowlist `.git/` Auditor (eliminates single-line INI bypass)
# ---------------------------------------------------------------------------

(def- git-sec-peg
  (peg/compile '(* "[" (capture (some (range "az")))
                   (? (* " \"" (capture (some (if-not (+ "\"" "\\") 1))) "\""))
                   "]" (any (+ " " "\t")) (? (* (+ "#" ";") (any 1))) -1)))

(def- git-allowed-keys
  {"core"   {"repositoryformatversion" true "filemode" true "bare" true
             "logallrefupdates" true "ignorecase" true "precomposeunicode" true
             "autocrlf" true "eol" true}
   "remote" {"url" true "fetch" true "pushurl" true}
   "branch" {"remote" true "merge" true "vscode-merge-base" true}})

(defn audit-git-dir
  "Audit `.git/` inside target tree with a strict positive allowlist: reject ANY symlink/special file inside `.git/`, reject `.git/config.worktree`/`commondir`/`objects/info/alternates`, reject non-.sample hooks, and strictly allowlist `.git/config` sections and keys (forbidding same-line section+key smuggling and line continuations)."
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
  (each bad-meta ["config.worktree" "commondir" "objects/info/alternates"]
    (when (os/lstat (common/path-join git-dir bad-meta))
      (error (string "refusing unauthorized git metadata file: .git/" bad-meta))))
  (def hooks-dir (common/path-join git-dir "hooks"))
  (when (common/dir-exists? hooks-dir)
    (each h (sort (os/dir hooks-dir))
      (when (not (string/has-suffix? ".sample" h))
        (error (string "refusing unauthorized git hook in target directory: .git/hooks/" h)))))
  (def cfg-p (common/path-join git-dir "config"))
  (when (common/file-exists? cfg-p)
    (def raw (string (slurp cfg-p)))
    (when (string/find "\r" raw)
      (error "refusing CR/CRLF line endings in .git/config"))
    (var cur-sec nil)
    (each raw-ln (string/split "\n" raw)
      (def ln (string/trim raw-ln))
      (when (and (> (length ln) 0) (not (string/has-prefix? "#" ln)) (not (string/has-prefix? ";" ln)))
        (when (string/has-suffix? "\\" ln)
          (error "refusing backslash line continuation in .git/config"))
        (if (string/has-prefix? "[" ln)
          (do
            (def m (peg/match git-sec-peg (string/ascii-lower ln)))
            (when (nil? m)
              (error (string "refusing malformed or same-line-assignment .git/config header: " ln)))
            (def sec-name (first m))
            (when (nil? (get git-allowed-keys sec-name))
              (error (string "refusing non-allowlisted .git/config section '[" sec-name "]'")))
            (set cur-sec sec-name))
          (do
            (when (nil? cur-sec)
              (error (string "refusing .git/config entry outside section: " ln)))
            (def eq (string/find "=" ln))
            (when (nil? eq)
              (error (string "refusing malformed .git/config line: " ln)))
            (def k (string/ascii-lower (string/trim (string/slice ln 0 eq))))
            (def v (string/trim (string/slice ln (+ eq 1))))
            (when (not (get-in git-allowed-keys [cur-sec k]))
              (error (string "refusing non-allowlisted .git/config key '" cur-sec "." k "'")))
            (when (and (= cur-sec "remote") (or (= k "url") (= k "pushurl")))
              # Strip optional outer quotes and enforce a positive safe remote URL scheme (blocks `"ext::..."` and custom `<helper>::` helpers).
              (def unq (if (and (>= (length v) 2) (string/has-prefix? "\"" v) (string/has-suffix? "\"" v))
                         (string/slice v 1 (- (length v) 1))
                         v))
              (def lv (string/ascii-lower (string/trim unq)))
              (when (or (string/find "::" lv)
                        (not (or (string/has-prefix? "https://" lv)
                                 (string/has-prefix? "http://" lv)
                                 (string/has-prefix? "ssh://" lv)
                                 (string/has-prefix? "git://" lv)
                                 (string/has-prefix? "git@" lv)
                                 (string/has-prefix? "file://" lv))))
                (error (string "refusing non-allowlisted git remote URL in .git/config: " v)))))))))
  true)

# ---------------------------------------------------------------------------
# Security Policy Evaluation & Enforcement (All 15 Bricks + Submodule Scopes)
# ---------------------------------------------------------------------------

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

(defn evaluate-kikko-options-nix
  "Enforce strict positive grammar parsing AND `--restrict-eval` sandboxed evaluation on `kikko-options.nix` against exact `brick-camels` (forbidding stub-differential operators, duplicate `mkMerge` leaves, `_type`/`__functor`, and any non-`config.kikko.bricks` keys)."
  [opts-path brick-camels]
  (def st (os/lstat opts-path))
  (when (or (nil? st) (not= (get st :mode) :file))
    (error (string "kikko-options.nix missing or not a regular file: " opts-path)))
  (def raw (string (slurp opts-path)))
  (parse-kikko-options-strict raw)

  (def tmp-dir (make-private-tmp-dir "kikko-opts-val"))
  (defer (try (rm-rf-simple tmp-dir) ([_] nil))
    (def tmp-p (common/path-join tmp-dir "kikko-options.nix"))
    (spit tmp-p raw)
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
  "Verify resolved brick settings across all 15 bricks PLUS per-VM/per-app submodule scopes (`vmAppGuests.apps.*`, `vmIsolatedHost.vms.*`, `vmGuiWayland.vms.*`) against `catalog.bootstrapContract.securityPolicy`. Fails closed unless weakened knobs are explicitly accepted in `ack-map`."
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
      (error "securityPolicy: vmAppGuests.apps must be an attrset"))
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

  # 3. Per-VM Host-exec & share policy under vmIsolatedHost.vms.<name>
  (when-let [iso-vms (get-in resolved-bricks-opts ["vmIsolatedHost" "vms"])]
    (when (not (dictionary? iso-vms))
      (error "securityPolicy: vmIsolatedHost.vms must be an attrset"))
    (each vname (sort (keys iso-vms))
      (def v (get iso-vms vname))
      (when (has-key? v "sharedDirReadOnly")
        (check-knob "vm-isolated-host" (string "vms." vname ".sharedDirReadOnly") true (get v "sharedDirReadOnly")))
      (when (has-key? v "allowUnsafeWritableShare")
        (check-knob "vm-isolated-host" (string "vms." vname ".allowUnsafeWritableShare") false (get v "allowUnsafeWritableShare")))
      (when (has-key? v "execStart")
        (def ex (get v "execStart"))
        (when (not (or (nil? ex) (= ex :null)))
          (check-knob "vm-isolated-host" (string "vms." vname ".execStart") "" ex)))
      (when (has-key? v "extraQemuArgs")
        (check-knob "vm-isolated-host" (string "vms." vname ".extraQemuArgs") @[] (get v "extraQemuArgs")))))

  # 4. Per-VM GUI/FIDO2/URL-broker Host-exec policy under vmGuiWayland.vms.<name>
  (when-let [gui-vms (get-in resolved-bricks-opts ["vmGuiWayland" "vms"])]
    (when (not (dictionary? gui-vms))
      (error "securityPolicy: vmGuiWayland.vms must be an attrset"))
    (each vname (sort (keys gui-vms))
      (def v (get gui-vms vname))
      (when (has-key? v "clipboardMode")
        (check-knob "vm-gui-wayland" (string "vms." vname ".clipboardMode") "explicit" (get v "clipboardMode")))
      (when-let [f2 (get v "fido2")]
        (when (and (dictionary? f2) (has-key? f2 "confirmTouch"))
          (check-knob "vm-gui-wayland" (string "vms." vname ".fido2.confirmTouch") true (get f2 "confirmTouch"))))
      (when-let [ub (get v "urlBroker")]
        (when (and (dictionary? ub) (has-key? ub "openCommand"))
          (check-knob "vm-gui-wayland" (string "vms." vname ".urlBroker.openCommand") "" (get ub "openCommand"))))))
  (sort accepted))

# ---------------------------------------------------------------------------
# Full Graph-Reachability & Follows Flake-Lock Verifier (P0-4)
# ---------------------------------------------------------------------------

(defn- resolve-lock-input-ref
  "Resolve a flake.lock input reference (either a node-name string or a non-empty `follows` path array, depth-capped at 16) starting from `root-name`."
  [nodes root-name ref &opt depth]
  (def d (or depth 0))
  (when (> d 16)
    (error "flake.lock: cyclic or overly deep follows reference (> 16 hops)"))
  (cond
    (string? ref) ref

    (indexed? ref)
    (do
      (when (= (length ref) 0)
        (error "flake.lock: empty follows path array is forbidden"))
      (var cur root-name)
      (each seg ref
        (def next-ref (get-in nodes [cur "inputs" seg]))
        (when (nil? next-ref)
          (error (string "flake.lock: broken follows path segment '" seg "' from node '" cur "'")))
        (set cur (if (string? next-ref) next-ref (resolve-lock-input-ref nodes root-name next-ref (+ d 1)))))
      cur)

    (error (string "flake.lock: invalid input reference: " ref))))

(defn validate-flake-lock-pins
  "Strictly verify `flake.lock`: `version >= 7`, exact root input set (`nixpkgs`, `disko`, plus `kikko` iff `expect-kikko?`), pinned `rev`/`narHash` on `nixpkgs` and `disko`, verified `disko.inputs.nixpkgs` follows `nixpkgs` (no shadowed `nixpkgs_2`), `kikko` follows `nixpkgs`/`disko` when present, and zero unreferenced/shadowed nodes."
  [lock-path catalog &opt expect-kikko?]
  (def st (os/lstat lock-path))
  (when (or (nil? st) (not= (get st :mode) :file))
    (error (string "flake.lock missing or not a regular file: " lock-path)))
  (def parsed (json/decode (slurp lock-path)))
  (def ver (get parsed "version"))
  (when (or (not (number? ver)) (< ver 7))
    (error (string "flake.lock: unsupported schema version (expected >= 7, got " ver ")")))
  (def nodes (get parsed "nodes"))
  (when (not (dictionary? nodes))
    (error "flake.lock: missing nodes map"))
  (def root-name (or (get parsed "root") "root"))
  (def root-node (get nodes root-name))
  (when (not (dictionary? root-node))
    (error (string "flake.lock: missing root node '" root-name "'")))
  (def root-inputs (get root-node "inputs"))
  (when (not (dictionary? root-inputs))
    (error "flake.lock: missing root inputs map"))

  # Enforce exact allowed root inputs
  (def allowed-root @{"nixpkgs" true "disko" true})
  (when expect-kikko? (put allowed-root "kikko" true))
  (each k (keys root-inputs)
    (when (not (get allowed-root k))
      (error (string "flake.lock: unauthorized extra root input '" k "'"))))
  (each k (keys allowed-root)
    (when (not (has-key? root-inputs k))
      (error (string "flake.lock: missing required root input '" k "'"))))

  # Resolve and verify nixpkgs & disko pins
  (def pins (or (get-in catalog ["bootstrapContract" "pinnedInputs"]) {}))
  (def np-node-name (resolve-lock-input-ref nodes root-name (get root-inputs "nixpkgs")))
  (def dk-node-name (resolve-lock-input-ref nodes root-name (get root-inputs "disko")))
  (each [inp nname] [["nixpkgs" np-node-name] ["disko" dk-node-name]]
    (def want (get pins inp))
    (def locked (get-in nodes [nname "locked"]))
    (when (not (dictionary? locked))
      (error (string "flake.lock: input '" inp "' (node '" nname "') missing locked object")))
    (when (and want (not= (get locked "rev") (get want "rev")))
      (error (string "flake.lock: input '" inp "' rev mismatch (expected " (get want "rev") ", got " (get locked "rev") ")")))
    (when (and want (not= (get locked "narHash") (get want "narHash")))
      (error (string "flake.lock: input '" inp "' narHash mismatch"))))

  # Verify disko.inputs.nixpkgs resolves to the exact same pinned nixpkgs node (blocks shadowed nixpkgs_2)
  (when-let [dk-np-ref (get-in nodes [dk-node-name "inputs" "nixpkgs"])]
    (def dk-np-node (resolve-lock-input-ref nodes root-name dk-np-ref))
    (when (not= dk-np-node np-node-name)
      (error (string "flake.lock: disko.inputs.nixpkgs resolves to shadowed node '" dk-np-node "' instead of '" np-node-name "'"))))

  # When kikko input is expected, verify its locked object & follows
  (when expect-kikko?
    (def kk-node-name (resolve-lock-input-ref nodes root-name (get root-inputs "kikko")))
    (def kk-locked (get-in nodes [kk-node-name "locked"]))
    (when (or (not (dictionary? kk-locked)) (not (string? (get kk-locked "narHash"))))
      (error "flake.lock: kikko input missing valid locked.narHash"))
    (when-let [kk-np (get-in nodes [kk-node-name "inputs" "nixpkgs"])]
      (when (not= (resolve-lock-input-ref nodes root-name kk-np) np-node-name)
        (error "flake.lock: kikko.inputs.nixpkgs resolves to a shadowed nixpkgs node")))
    (when-let [kk-dk (get-in nodes [kk-node-name "inputs" "disko"])]
      (when (not= (resolve-lock-input-ref nodes root-name kk-dk) dk-node-name)
        (error "flake.lock: kikko.inputs.disko resolves to a shadowed disko node"))))

  # Graph reachability check: reject unreferenced/shadowed nodes in flake.lock
  (def reachable @{root-name true})
  (def queue @[root-name])
  (while (> (length queue) 0)
    (def cur (array/pop queue))
    (when-let [inps (get-in nodes [cur "inputs"])]
      (when (dictionary? inps)
        (each [_ ref] (pairs inps)
          (def tgt (resolve-lock-input-ref nodes root-name ref))
          (when (nil? (get nodes tgt))
            (error (string "flake.lock: dangling node reference '" tgt "'")))
          (when (not (get reachable tgt))
            (put reachable tgt true)
            (array/push queue tgt))))))
  (each nname (keys nodes)
    (when (not (get reachable nname))
      (error (string "flake.lock: unreferenced/shadowed node '" nname "' forbidden"))))
  true)
