#!/usr/bin/env janet
# scripts/check-docs.janet
# Markdown link/anchor validator and cross-layer documentation drift detector for Kikko.
# Verifies:
#   1. Relative links and `#heading` anchors across README.md, AGENTS.md, docs/*.md, and .agents/**/*.md
#   2. 1:1 language toggle & default parity across lib/engine.nix, guests/sandbox/default.nix, and docs/languages-and-editor.md
#   3. 1:1 Guest VM blueprint documentation parity across ./guests/<name>/default.nix and docs/vm-profiles.md

(import ./lib/common)

(defn- strip-inline-code
  "Replace inline backtick spans with spaces of equal length so `[x](y)` inside code is ignored."
  [line]
  (def buf @"")
  (def len (length line))
  (var i 0)
  (while (< i len)
    (if (= (get line i) (chr "`"))
      (do
        (var ticks 0)
        (while (and (< i len) (= (get line i) (chr "`")))
          (++ ticks)
          (++ i))
        (def close-seq (string/repeat "`" ticks))
        (def found (string/find close-seq line i))
        (if found
          (do
            (buffer/push-string buf (string/repeat " " (+ ticks (- found i) ticks)))
            (set i (+ found ticks)))
          (buffer/push-string buf close-seq)))
      (do
        (buffer/push-byte buf (get line i))
        (++ i))))
  (string buf))

(defn- gfm-slug
  "Convert a Markdown heading text into a GitHub-Flavored Markdown anchor slug."
  [raw-heading]
  # Strip inline links `[text](url)` -> `text` and backticks
  (var h (string/trim raw-heading))
  # Strip trailing `#` characters if ATX closed
  (set h (string/trimr h " #"))
  (def out @"")
  (def len (length h))
  (var i 0)
  (while (< i len)
    (def b (get h i))
    (cond
      # Inline link `[label](target)` -> keep `label`
      (= b (chr "["))
      (++ i)

      (and (= b (chr "]")) (< (+ i 1) len) (= (get h (+ i 1)) (chr "(")))
      (do
        (+= i 2)
        (while (and (< i len) (not= (get h i) (chr ")")))
          (++ i))
        (when (< i len) (++ i)))

      (and (>= b (chr "A")) (<= b (chr "Z")))
      (do (buffer/push-byte out (+ b 32)) (++ i))

      (or (and (>= b (chr "a")) (<= b (chr "z")))
          (and (>= b (chr "0")) (<= b (chr "9")))
          (= b (chr "-"))
          (= b (chr "_"))
          (>= b 0x80))
      (do (buffer/push-byte out b) (++ i))

      (= b (chr " "))
      (do (buffer/push-byte out (chr "-")) (++ i))

      # Punctuation (`()`, `/`, `.`, `:`, `` ` ``, `&`, `+`, `*`, etc.) is dropped by GFM
      (++ i)))
  (string out))

(defn- collect-md-headings
  "Extract the set of GFM `#heading` slugs defined inside a Markdown file."
  [abs-md-path heading-cache]
  (when-let [cached (get heading-cache abs-md-path)]
    (break cached))
  (def slugs @{})
  (def counts @{})
  (def lines (string/split "\n" (slurp abs-md-path)))
  (var fence nil)
  (each raw-ln lines
    (def ln (string/trimr raw-ln "\r"))
    (def tln (string/triml ln))
    (def fence-m (peg/match '(* (<- (+ (at-least 3 "`") (at-least 3 "~")))) tln))
    (if fence-m
      (do
        (def mk (first fence-m))
        (if (nil? fence)
          (set fence mk)
          (when (and (= (get mk 0) (get fence 0)) (>= (length mk) (length fence)))
            (set fence nil))))
      (when (and (nil? fence) (string/has-prefix? "#" tln))
        (def hm (peg/match '(* (between 1 6 "#") (some " ") (<- (to -1))) tln))
        (when hm
          (def base (gfm-slug (first hm)))
          (when (not= base "")
            (def n (get counts base 0))
            (put counts base (+ n 1))
            (def final-slug (if (= n 0) base (string base "-" n)))
            (put slugs final-slug true))))))
  (put heading-cache abs-md-path slugs)
  slugs)

(defn- normalize-rel-target
  [base-dir rel-url]
  (def joined (if (string/has-prefix? "/" rel-url) rel-url (common/path-join base-dir rel-url)))
  (def parts (string/split "/" joined))
  (def stack @[])
  (def abs? (string/has-prefix? "/" joined))
  (each p parts
    (cond
      (or (= p "") (= p ".")) nil
      (= p "..") (when (> (length stack) 0) (array/pop stack))
      (array/push stack p)))
  (string (if abs? "/" "") (string/join stack "/")))

(defn- check-markdown-links
  [repo-root errors]
  (def md-files
    (common/walk-files repo-root
      (fn [rel _abs] (string/has-suffix? ".md" rel))))
  (def heading-cache @{})
  (def link-peg
    (peg/compile
      ~{:main (any (+ (* "[" (thru "](") (<- (to (+ ")" " " "\t"))) (thru ")")) 1))}))

  (each rel md-files
    (def abs (common/path-join repo-root rel))
    (def file-dir (common/parent-dir abs))
    (def lines (string/split "\n" (slurp abs)))
    (var fence nil)
    (for idx 0 (length lines)
      (def ln (string/trimr (get lines idx) "\r"))
      (def tln (string/triml ln))
      (def fence-m (peg/match '(* (<- (+ (at-least 3 "`") (at-least 3 "~")))) tln))
      (if fence-m
        (do
          (def mk (first fence-m))
          (if (nil? fence)
            (set fence mk)
            (when (and (= (get mk 0) (get fence 0)) (>= (length mk) (length fence)))
              (set fence nil))))
        (when (nil? fence)
          (def clean-ln (strip-inline-code ln))
          (def targets (or (peg/match link-peg clean-ln) @[]))
          (each raw-target targets
            (when (and (not= raw-target "")
                       (not (string/has-prefix? "http://" raw-target))
                       (not (string/has-prefix? "https://" raw-target))
                       (not (string/has-prefix? "mailto:" raw-target))
                       (not (string/has-prefix? "file://" raw-target))
                       (not (string/has-prefix? "conversation://" raw-target)))
              (def hash-pos (string/find "#" raw-target))
              (def path-part (if hash-pos (string/slice raw-target 0 hash-pos) raw-target))
              (def frag-part (if hash-pos (string/slice raw-target (+ hash-pos 1)) nil))
              (def resolved
                (if (= path-part "")
                  abs
                  (normalize-rel-target file-dir path-part)))
              (if (nil? (os/stat resolved))
                (array/push errors
                  (string rel ":" (+ idx 1) ": broken relative link `" raw-target "` (target not found)"))
                (when (and frag-part
                           (not= frag-part "")
                           (string/has-suffix? ".md" resolved)
                           (common/file-exists? resolved)
                           (nil? (peg/match '(* "L" (some (range "09"))) frag-part)))
                  (def slugs (collect-md-headings resolved heading-cache))
                  (when (not (get slugs frag-part))
                    (array/push errors
                      (string rel ":" (+ idx 1)
                              ": broken Markdown anchor `#" frag-part "` in `" raw-target "`")))))))))))
  (length md-files))

(defn- parse-nix-lang-block
  "Extract `{lang -> bool}` from a `languages = { ... };` block in a Nix file."
  [abs-path]
  (def src (slurp abs-path))
  (def start (string/find "languages = {" src))
  (when (nil? start)
    (error (string "Could not locate `languages = {` block in " abs-path)))
  (def end-pos (string/find "};" src start))
  (def block (string/slice src start end-pos))
  (def out @{})
  (def entry-peg
    (peg/compile
      ~{:ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :ws (any (set " \t"))
        :main (* :ws (<- :ident) :ws "=" :ws (<- (+ "true" "false")) :ws ";")}))
  (each ln (string/split "\n" block)
    (when-let [m (peg/match entry-peg ln)]
      (put out (get m 0) (= (get m 1) "true"))))
  out)

(defn- check-language-and-guest-sync
  [repo-root errors]
  # 1. Verify lib/engine.nix <-> (optional explicit languages block in guests/sandbox/default.nix) <-> docs/languages-and-editor.md
  (def engine-langs (parse-nix-lang-block (common/path-join repo-root "lib/engine.nix")))
  (def sandbox-path (common/path-join repo-root "guests/sandbox/default.nix"))
  (def sandbox-src (slurp sandbox-path))
  (when (string/find "languages = {" sandbox-src)
    (def sandbox-langs (parse-nix-lang-block sandbox-path))
    (each k (sort (keys engine-langs))
      (if (nil? (get sandbox-langs k))
        (array/push errors
          (string "guests/sandbox/default.nix: missing language key `" k "` from lib/engine.nix"))
        (when (not= (get engine-langs k) (get sandbox-langs k))
          (array/push errors
            (string "guests/sandbox/default.nix: default mismatch for `" k
                    "` (engine=" (get engine-langs k) ", sandbox=" (get sandbox-langs k) ")")))))

    (each k (sort (keys sandbox-langs))
      (when (nil? (get engine-langs k))
        (array/push errors
          (string "guests/sandbox/default.nix: extra language key `" k "` not present in lib/engine.nix")))))

  (def lang-doc-path (common/path-join repo-root "docs/languages-and-editor.md"))
  (def lang-doc (slurp lang-doc-path))
  (def default-tbl-row
    (peg/compile
      ~{:ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :ws (any " ")
        :main (* "|" :ws "`" (<- :ident) "`" :ws "|" :ws "`true`" :ws "|")}))
  (def opt-tbl-row
    (peg/compile
      ~{:ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :ws (any " ")
        :main (* "|" :ws "`" (<- :ident) "`" :ws "|" :ws (not "`true`") (not "Default"))}))

  (def doc-default @{})
  (def doc-optional @{})
  (var in-lang-section nil)
  (each ln (string/split "\n" lang-doc)
    (cond
      (string/has-prefix? "### Default-Enabled" ln) (set in-lang-section :default)
      (string/has-prefix? "### Optional Gated" ln)  (set in-lang-section :optional)
      (string/has-prefix? "## " ln)                 (set in-lang-section nil))
    (if-let [m1 (peg/match default-tbl-row ln)]
      (put doc-default (first m1) true)
      (when-let [m2 (peg/match opt-tbl-row ln)]
        (def key (first m2))
        (when (= in-lang-section :optional)
          (put doc-optional key true)))))

  (each k (sort (keys doc-default))
    (when (nil? (get engine-langs k))
      (array/push errors
        (string "docs/languages-and-editor.md: stale language `" k "` in Default-Enabled table (not in lib/engine.nix)"))))
  (each k (sort (keys doc-optional))
    (when (nil? (get engine-langs k))
      (array/push errors
        (string "docs/languages-and-editor.md: stale language `" k "` in Optional Gated table (not in lib/engine.nix)"))))

  (each k (sort (keys engine-langs))
    (if (get engine-langs k)
      (when (not (get doc-default k))
        (array/push errors
          (string "docs/languages-and-editor.md: default-enabled language `" k
                  "` missing from Default-Enabled table")))
      (when (not (get doc-optional k))
        (array/push errors
          (string "docs/languages-and-editor.md: optional language `" k
                  "` missing from Optional Gated Languages table")))))

  # 2. Verify every `./guests/<name>/default.nix` directory is documented as a code token in `docs/vm-profiles.md`
  (def guests-dir (common/path-join repo-root "guests"))
  (def vm-profiles-doc (slurp (common/path-join repo-root "docs/vm-profiles.md")))
  (each entry (sort (os/dir guests-dir))
    (def sub-default (common/path-join guests-dir entry "default.nix"))
    (when (common/file-exists? sub-default)
      (when (not (or (string/find (string "guests." entry) vm-profiles-doc)
                     (string/find (string "`" entry "`") vm-profiles-doc)
                     (string/find (string "guests/" entry) vm-profiles-doc)))
        (array/push errors
          (string "docs/vm-profiles.md: guest blueprint `guests." entry "` is not documented"))))))

(defn- check-templates-and-scdoc
  "Verify zero stray `.in`/`.nix` template wrappers exist under `resources/{etc,dotfiles,docs}`, and all `scdoc(5)` man pages have valid headers and balanced ``` fences."
  [repo-root rendered-docs errors]
  (def stray-wrappers
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (or (string/has-prefix? "resources/etc/" rel)
                 (string/has-prefix? "resources/dotfiles/" rel)
                 (string/has-prefix? "resources/docs/" rel))
             (or (string/has-suffix? ".in" rel)
                 (string/has-suffix? ".nix" rel))))))
  (each rel stray-wrappers
    (array/push errors (string rel ": stray `.in`/`.nix` template wrapper found (use canonical `.tmpl` for `gomplate`)")))

  (def scd-files
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (string/has-prefix? "resources/docs/man/" rel)
             (or (string/has-suffix? ".scd" rel)
                 (string/has-suffix? ".scd.tmpl" rel))))))
  (each rel scd-files
    (def is-tmpl? (string/has-suffix? ".tmpl" rel))
    (def out-key
      (let [sub (string/slice rel (length "resources/docs/"))]
        (if is-tmpl?
          (string/slice sub 0 (- (length sub) 5))
          sub)))
    (def src
      (if is-tmpl?
        (or (and rendered-docs (get rendered-docs out-key))
            (slurp (common/path-join repo-root rel)))
        (slurp (common/path-join repo-root rel))))
    (when src
      (def lines (string/split "\n" src))
      (def first-line (string/trimr (get lines 0 "") "\r"))
      (when (nil? (peg/match '(* (some (+ (range "az" "AZ" "09") "." "-" "_")) "(" (range "19") ")") first-line))
        (array/push errors (string rel ":1: invalid scdoc(5) header `" first-line "`")))
      (var fence-open false)
      (each raw-ln lines
        (when (= (string/trim (string/trimr raw-ln "\r")) "```")
          (set fence-open (not fence-open))))
      (when fence-open
        (array/push errors (string rel ": unclosed ``` literal block in scdoc template")))))
  (length scd-files))

(defn check-repo-docs
  "Run all Markdown link/anchor, scdoc template, and schema-to-documentation sync checks."
  [repo-root &named rendered-docs]
  (def errors @[])
  (def md-count (check-markdown-links repo-root errors))
  (def tmpl-count (check-templates-and-scdoc repo-root rendered-docs errors))
  (check-language-and-guest-sync repo-root errors)
  {:ok (= (length errors) 0)
   :md-count md-count
   :tmpl-count tmpl-count
   :errors errors})

(defn main
  [& _args]
  (def repo-root (common/find-repo-root))
  (def res (check-repo-docs repo-root))
  (if (get res :ok)
    (do
      (print (string "[PASS] docs: links, anchors, language tables, and guest blueprints verified across "
                     (get res :md-count) " Markdown files."))
      (os/exit 0))
    (do
      (each err (get res :errors)
        (eprint "  [FAIL] " err))
      (eprint (string "[FAIL] docs: " (length (get res :errors)) " error(s) found."))
      (os/exit 1))))
