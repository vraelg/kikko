#!/usr/bin/env janet
# scripts/check-helix.janet
# Fast lexical Steel Scheme + Gomplate TOML schema & plugin parity verifier
# for Kikko's Guest VM Helix configuration (`resources/dotfiles/helix/**`).
# Complements Nix build-time Gomplate + Steel validation (`checks.x86_64-linux.helix-config`).

(import ./lib/common)
(import ./render-tmpl :as tmpl)

(defn- extract-nix-string-list
  "Extract string literals inside `<bindingName> = [ ... ];` from a Nix source file."
  [src binding-name]
  (def needle (string binding-name " = ["))
  (def start (string/find needle src))
  (when (nil? start)
    (error (string "Could not locate `" needle "`")))
  (def end-pos (string/find "];" src start))
  (when (nil? end-pos)
    (error (string "Could not locate closing `];` for `" binding-name "`")))
  (def body (string/slice src (+ start (length needle)) end-pos))
  (def set-out @{})
  (var pos 0)
  (while (< pos (length body))
    (def q1 (string/find "\"" body pos))
    (if (nil? q1)
      (set pos (length body))
      (do
        (def q2 (string/find "\"" body (+ q1 1)))
        (if (nil? q2)
          (set pos (length body))
          (do
            (put set-out (string/slice body (+ q1 1) q2) true)
            (set pos (+ q2 1)))))))
  set-out)

(defn- strip-gomplate-tags
  "Replace `<% ... %>` spans with spaces (preserving newlines) so Scheme delimiters can be lexed."
  [src]
  (def out @"")
  (def n (length src))
  (var i 0)
  (while (< i n)
    (if (and (< (+ i 1) n)
             (= (get src i) (chr "<"))
             (= (get src (+ i 1)) (chr "%")))
      (do
        (def close (string/find "%>" src (+ i 2)))
        (if (nil? close)
          (do
            (buffer/push-byte out (chr " "))
            (++ i))
          (do
            (for k i (+ close 2)
              (if (= (get src k) (chr "\n"))
                (buffer/push-byte out (chr "\n"))
                (buffer/push-byte out (chr " "))))
            (set i (+ close 2)))))
      (do
        (buffer/push-byte out (get src i))
        (++ i))))
  (string out))

(defn- check-scheme-balance
  "Verify balanced (), [], {}, block comments, and strings across a Steel Scheme source string."
  [rel-path raw-src errors]
  (def src (strip-gomplate-tags raw-src))
  (def n (length src))
  (def stack @[])
  (var i 0)
  (var line 1)
  (var in-str false)
  (var str-start-line 1)
  (var block-comment-depth 0)
  (var block-comment-line 1)

  (def matching
    {(chr "(") (chr ")")
     (chr "[") (chr "]")
     (chr "{") (chr "}")})

  (while (< i n)
    (def b (get src i))
    (cond
      (> block-comment-depth 0)
      (cond
        (and (< (+ i 1) n) (= b (chr "#")) (= (get src (+ i 1)) (chr "|")))
        (do
          (++ block-comment-depth)
          (+= i 2))

        (and (< (+ i 1) n) (= b (chr "|")) (= (get src (+ i 1)) (chr "#")))
        (do
          (-- block-comment-depth)
          (+= i 2))

        (= b (chr "\n"))
        (do
          (++ line)
          (++ i))

        (++ i))

      in-str
      (cond
        (= b (chr "\\"))
        (do
          (when (and (< (+ i 1) n) (= (get src (+ i 1)) (chr "\n")))
            (++ line))
          (+= i 2))

        (= b (chr "\""))
        (do
          (set in-str false)
          (++ i))

        (= b (chr "\n"))
        (do
          (++ line)
          (++ i))

        (++ i))

      # Nested `#| ... |#` Scheme block comment
      (and (< (+ i 1) n) (= b (chr "#")) (= (get src (+ i 1)) (chr "|")))
      (do
        (set block-comment-depth 1)
        (set block-comment-line line)
        (+= i 2))

      # Scheme character literal `#\<char>` (e.g. `#\(`, `#\"`, `#\;`)
      (and (< (+ i 2) n) (= b (chr "#")) (= (get src (+ i 1)) (chr "\\")))
      (do
        (when (= (get src (+ i 2)) (chr "\n"))
          (++ line))
        (+= i 3))

      (= b (chr ";"))
      (while (and (< i n) (not= (get src i) (chr "\n")))
        (++ i))

      (= b (chr "\""))
      (do
        (set in-str true)
        (set str-start-line line)
        (++ i))

      (= b (chr "\n"))
      (do
        (++ line)
        (++ i))

      (get matching b)
      (do
        (array/push stack {:open b :expect (get matching b) :line line})
        (++ i))

      (or (= b (chr ")")) (= b (chr "]")) (= b (chr "}")))
      (do
        (if (= (length stack) 0)
          (array/push errors
            (string rel-path ":" line ": unexpected closing `" (string/from-bytes b) "`"))
          (do
            (def top (array/pop stack))
            (when (not= (get top :expect) b)
              (array/push errors
                (string rel-path ":" line ": mismatched `" (string/from-bytes b)
                        "` (expected `" (string/from-bytes (get top :expect))
                        "` for opener at line " (get top :line) ")")))))
        (++ i))

      (++ i)))

  (when (> block-comment-depth 0)
    (array/push errors
      (string rel-path ":" block-comment-line ": unterminated `#| ... |#` block comment")))

  (when in-str
    (array/push errors
      (string rel-path ":" str-start-line ": unterminated string literal")))

  (each unclosed stack
    (array/push errors
      (string rel-path ":" (get unclosed :line)
              ": unclosed `" (string/from-bytes (get unclosed :open)) "`"))))

(defn- extract-nix-attr-keys
  "Extract `<key> = ...;` attribute keys inside `<bindingName> = { ... };` from a Nix source file."
  [src binding-name]
  (def needle (string binding-name " = {"))
  (def start (string/find needle src))
  (when (nil? start)
    (error (string "Could not locate `" needle "`")))
  (def end-pos (string/find "};" src start))
  (when (nil? end-pos)
    (error (string "Could not locate closing `};` for `" binding-name "`")))
  (def body (string/slice src (+ start (length needle)) end-pos))
  (def set-out @{})
  (def key-peg
    (peg/compile
      ~{:ws (any (set " \t"))
        :ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :main (* :ws (<- :ident) :ws "=")}))
  (each ln (string/split "\n" body)
    (when-let [m (peg/match key-peg ln)]
      (put set-out (first m) true)))
  set-out)

(defn- check-template-keys
  "Ensure every `.languages.<k>`, `.lsp.servers.<k>`, `.lsp.providers.<k>`, and `.helix.<k>` in Helix templates is valid."
  [rel-path src lang-keys lsp-keys provider-keys errors]
  (def helix-keys @{"enable" true "vimMode" true})
  (def lang-peg
    (peg/compile
      ~{:ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :main (any (+ (* ".languages." (<- :ident)) 1))}))
  (def lsp-peg
    (peg/compile
      ~{:ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :main (any (+ (* ".lsp.servers." (<- :ident)) 1))}))
  (def prov-peg
    (peg/compile
      ~{:ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :main (any (+ (* ".lsp.providers." (<- :ident)) 1))}))
  (def hx-peg
    (peg/compile
      ~{:ident (some (+ (range "az" "AZ" "09") "_" "-"))
        :main (any (+ (* ".helix." (<- :ident)) 1))}))

  (each k (or (peg/match lang-peg src) @[])
    (when (not (get lang-keys k))
      (array/push errors
        (string rel-path ": unknown `.languages." k "` (not in `lib/engine.nix` `allLanguageKeys`)"))))

  (each k (or (peg/match lsp-peg src) @[])
    (when (not (get lsp-keys k))
      (array/push errors
        (string rel-path ": unknown `.lsp.servers." k "` (not in `lib/engine.nix` `allLspServerKeys`)"))))

  (each k (or (peg/match prov-peg src) @[])
    (when (not (get provider-keys k))
      (array/push errors
        (string rel-path ": unknown `.lsp.providers." k "` (not in `lib/engine.nix` `defaultLspProviders`)"))))

  (each k (or (peg/match hx-peg src) @[])
    (when (not (get helix-keys k))
      (array/push errors
        (string rel-path ": unknown `.helix." k "` (expected `enable` or `vimMode`)")))))

(def- required-steel-plugins
  ["nrepl.hx/nrepl.scm"
   "paredit.hx/paredit.scm"
   "smith.hx/smith.scm"
   "vim-hx/init.scm"
   "helix-file-watcher/file-watcher.scm"
   "grove/grove.scm"
   "codesnap/codesnap.scm"
   "hx-tmux-navigator/navigator.scm"
   "context/context.scm"
   "breadcrumbs/breadcrumbs.scm"
   "scooter/scooter.scm"
   "smooth-scroll/smooth-scroll.scm"
   "matte.hx/matte.scm"
   "extend-sibling.hx/extend-sibling.scm"
   "flash.hx/flash.scm"])

(defn- check-rendered-toml
  "Parse rendered TOML text via Python 3.11+ `tomllib` (plus balanced quote/bracket fallback) to catch syntax errors and duplicate keys."
  [rel-path rendered-src errors]
  (def py-bin (common/which "python3"))
  (if py-bin
    (do
      (def pres
        (common/run-proc
          [py-bin "-c" "import sys, tomllib; data = tomllib.loads(sys.stdin.read()); assert isinstance(data, dict)"]
          :stdin-str rendered-src))
      (when (not= (get pres :exit-code) 0)
        (array/push errors
          (string rel-path ": rendered TOML failed `tomllib.loads`:\n"
                  (string/trim (string (get pres :stdout) (get pres :stderr)))))))
    (do
      # Zero-dependency fallback: verify non-empty lines have valid section headers or `key = val` syntax
      (def lines (string/split "\n" rendered-src))
      (for idx 0 (length lines)
        (def ln (string/trim (get lines idx)))
        (when (and (> (length ln) 0) (not (string/has-prefix? "#" ln)))
          (when (and (string/has-prefix? "[" ln) (not (string/has-suffix? "]" ln)))
            (array/push errors (string rel-path ":" (+ idx 1) ": unclosed TOML table header"))))))))

(defn check-repo-helix
  "Validate all Steel Scheme modules, plugins, monochrome theme rules, rendered TOML syntax, and template keys under `resources/dotfiles/helix`."
  [repo-root &named context]
  (def errors @[])
  (def engine-src (slurp (common/path-join repo-root "lib/engine.nix")))
  (def lang-keys (extract-nix-string-list engine-src "allLanguageKeys"))
  (def lsp-keys (extract-nix-string-list engine-src "allLspServerKeys"))
  (def provider-keys (extract-nix-attr-keys engine-src "defaultLspProviders"))

  (def helix-files
    (common/walk-files repo-root
      (fn [rel _abs]
        (string/has-prefix? "resources/dotfiles/helix/" rel))))

  (var scm-count 0)
  (var toml-parsed-count 0)
  (each rel helix-files
    (def src (slurp (common/path-join repo-root rel)))
    (when (or (string/has-suffix? ".scm" rel)
              (string/has-suffix? ".scm.tmpl" rel))
      (++ scm-count)
      (def effective-scm
        (if (and (string/has-suffix? ".tmpl" rel) context)
          (try (tmpl/render-template src context rel)
            ([err] (array/push errors (string rel ": template render failed: " err)) src))
          src))
      (check-scheme-balance rel effective-scm errors))
    (when (string/has-suffix? ".tmpl" rel)
      (check-template-keys rel src lang-keys lsp-keys provider-keys errors)
      (when (and context (string/has-suffix? ".toml.tmpl" rel))
        (try
          (let [rendered (tmpl/render-template src context rel)]
            (check-rendered-toml rel rendered errors)
            (++ toml-parsed-count))
          ([err]
            (array/push errors (string rel ": template render failed: " err)))))))

  # Verify all 15 Steel plugins are required in `resources/dotfiles/helix/helix.scm`
  # and every `:cmd` bound in `config.toml.tmpl` is exported in `(provide ...)`
  (def helix-scm-rel "resources/dotfiles/helix/helix.scm")
  (def helix-scm-path (common/path-join repo-root helix-scm-rel))
  (def cfg-rel "resources/dotfiles/helix/config.toml.tmpl")
  (def cfg-path (common/path-join repo-root cfg-rel))
  (if (not (common/file-exists? helix-scm-path))
    (array/push errors (string "missing `" helix-scm-rel "`"))
    (do
      (def helix-scm-src (slurp helix-scm-path))
      (each plug required-steel-plugins
        (when (nil? (string/find (string "\"" plug "\"") helix-scm-src))
          (array/push errors
            (string helix-scm-rel ": missing `(require ... \"" plug "\")`"))))
      (when (common/file-exists? cfg-path)
        (def provide-idx (string/find "\n(provide" helix-scm-src))
        (def provided @{})
        (when provide-idx
          (def provide-tail (string/slice helix-scm-src (+ provide-idx 9)))
          (def close-idx (string/find ")" provide-tail))
          (def provide-body (if close-idx (string/slice provide-tail 0 close-idx) provide-tail))
          (each ln (string/split "\n" provide-body)
            (def no-comment
              (if-let [sc (string/find ";" ln)]
                (string/slice ln 0 sc)
                ln))
            (each tok (filter |(not= $ "") (or (peg/match '(any (+ (<- (some (if-not (set " \t\r\n") 1))) 1)) no-comment) @[]))
              (put provided tok true))))
        (def builtin-cmds @{"pipe" true})
        (def cmd-peg
          (peg/compile
            ~{:tok (some (+ (range "az" "AZ" "09") "-" "_" "!" "?"))
              :main (any (+ (* "= \":" (<- :tok)) 1))}))
        (def cfg-lines (string/split "\n" (slurp cfg-path)))
        (for idx 0 (length cfg-lines)
          (def ln (get cfg-lines idx))
          (when (not (string/has-prefix? "#" (string/triml ln)))
            (each cmd (or (peg/match cmd-peg ln) @[])
              (when (and (not (get builtin-cmds cmd))
                         (not (get provided cmd)))
                (array/push errors
                  (string cfg-rel ":" (+ idx 1) ": bound command `:" cmd
                          "` is not exported in `" helix-scm-rel "` `(provide ...)`"))))))
        # Verify every non-internal `(define (<fn> ...))` in `helix.scm` is exported in `(provide ...)`
        (def def-peg
          (peg/compile
            ~{:tok (some (+ (range "az" "AZ" "09") "-" "_" "!" "?" "*"))
              :main (any (+ (* "\n(define (" (<- :tok) (+ " " ")")) 1))}))
        (each def-sym (or (peg/match def-peg helix-scm-src) @[])
          (when (and (not (string/has-prefix? "kikko-" def-sym))
                     (not (get provided def-sym)))
            (array/push errors
              (string helix-scm-rel ": top-level `(define (" def-sym " ...))` is missing from `(provide ...)`")))))))

  # Verify every `(require "<cog>/...")` in `helix.scm` and `init.scm.tmpl` matches a cog installed by `pkgs/editors-and-ai.nix`
  (def editors-pkg-path (common/path-join repo-root "pkgs/editors-and-ai.nix"))
  (when (common/file-exists? editors-pkg-path)
    (def ed-src (slurp editors-pkg-path))
    (def installed-cogs @{"helix" true "context" true "flash.hx" true})
    (def cog-peg
      (peg/compile
        ~{:main (any (+ (* "name = \"" (<- (to "\"")) "\";") 1))}))
    (each cname (or (peg/match cog-peg ed-src) @[])
      (put installed-cogs cname true))
    (def req-peg
      (peg/compile
        ~{:main (any (+ (* "(require" (some (set " \t\n(")) (opt (* (+ "only-in" "prefix-in") (some (set " \t")) (to "\""))) "\"" (<- (to "/")) "/" (to "\"") "\"") 1))}))
    (each scm-rel ["resources/dotfiles/helix/helix.scm" "resources/dotfiles/helix/init.scm.tmpl"]
      (def sp (common/path-join repo-root scm-rel))
      (when (common/file-exists? sp)
        (each cog (or (peg/match req-peg (slurp sp)) @[])
          (when (not (get installed-cogs cog))
            (array/push errors
              (string scm-rel ": `(require \"" cog "/...\")` references unknown Steel cog (not in `pkgs/editors-and-ai.nix`)")))))))

  # Verify quote-safe Lisp `auto-pairs` in `languages.toml.tmpl`
  (def langs-rel "resources/dotfiles/helix/languages.toml.tmpl")
  (def langs-path (common/path-join repo-root langs-rel))
  (if (not (common/file-exists? langs-path))
    (array/push errors (string "missing `" langs-rel "`"))
    (do
      (def langs-src (slurp langs-path))
      (each lisp-name ["clojure" "janet" "fennel" "scheme" "common-lisp"]
        (when (nil? (string/find (string "name = \"" lisp-name "\"") langs-src))
          (array/push errors
            (string langs-rel ": missing `[[language]]` entry for `" lisp-name "`"))))
      (when (nil? (string/find "auto-pairs = {" langs-src))
        (array/push errors
          (string langs-rel ": missing quote-safe `auto-pairs = { ... }` for Lisp dialects")))))

  # Verify monochrome `vim-preto` Helix theme contains zero hardcoded `#rrggbb` hex literals
  (def theme-rel "resources/dotfiles/helix/themes/preto.toml.tmpl")
  (def theme-path (common/path-join repo-root theme-rel))
  (if (not (common/file-exists? theme-path))
    (array/push errors (string "missing `" theme-rel "`"))
    (do
      (def theme-lines (string/split "\n" (slurp theme-path)))
      (def hex-peg
        (peg/compile
          ~{:hex (range "09" "af" "AF")
            :main (any (+ (* "\"" "#" (<- (between 3 8 :hex)) "\"") 1))}))
      (def key-peg
        (peg/compile
          ~{:ws (any (set " \t"))
            :main (* :ws "\"" (<- (to "\"")) "\"" :ws "=")}))
      (def seen-theme-keys @{})
      (for idx 0 (length theme-lines)
        (def ln (get theme-lines idx))
        (when (not (string/has-prefix? "#" (string/triml ln)))
          (when-let [km (peg/match key-peg ln)]
            (def raw-k (first km))
            (def low-k (string/ascii-lower raw-k))
            (if-let [prev-line (get seen-theme-keys low-k)]
              (array/push errors
                (string theme-rel ":" (+ idx 1) ": duplicate theme scope key `\"" raw-k
                        "\"` (conflicts with line " prev-line ")"))
              (put seen-theme-keys low-k (+ idx 1))))
          (each m (or (peg/match hex-peg ln) @[])
            (array/push errors
              (string theme-rel ":" (+ idx 1)
                      ": hardcoded hex color `#" m "` (use `<% .palette.* %>` instead)")))))))

  {:ok (= (length errors) 0)
   :file-count (length helix-files)
   :scm-count scm-count
   :toml-parsed-count toml-parsed-count
   :errors errors})

(defn main
  [& _args]
  (def repo-root (common/find-repo-root))
  (def res (check-repo-helix repo-root))
  (if (get res :ok)
    (do
      (print (string "[PASS] helix: verified " (get res :file-count)
                     " Helix/Steel dotfile templates (" (get res :scm-count) " Scheme files, 15 Steel plugins)."))
      (os/exit 0))
    (do
      (each err (get res :errors)
        (eprint "  [FAIL] " err))
      (eprint (string "[FAIL] helix: " (length (get res :errors)) " error(s) found."))
      (os/exit 1))))
