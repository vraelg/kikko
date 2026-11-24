#!/usr/bin/env janet
# scripts/gen-api-docs.janet
# Offline RFC 145 (`/** ... */`) Nix API reference Markdown generator for Kikko.
# Produces `lib.md`, `guests.md`, and `modules.md` covering `./lib/`, `./guests/`,
# and `./modules/` + top-level NixOS entrypoints without requiring network access
# or Haskell/Cargo build-time toolchains.

(import ./lib/common)

(defn- ident-char?
  [b]
  (or (and (>= b (chr "a")) (<= b (chr "z")))
      (and (>= b (chr "A")) (<= b (chr "Z")))
      (and (>= b (chr "0")) (<= b (chr "9")))
      (= b (chr "_"))
      (= b (chr "-"))
      (= b (chr "'"))
      (= b (chr "."))))

(defn- strip-common-indent
  [lines]
  (var min-indent nil)
  (each ln lines
    (def trimmed (string/trim ln))
    (when (not= trimmed "")
      (var spaces 0)
      (while (and (< spaces (length ln))
                  (or (= (get ln spaces) (chr " "))
                      (= (get ln spaces) (chr "\t"))))
        (++ spaces))
      (when (or (nil? min-indent) (< spaces min-indent))
        (set min-indent spaces))))
  (def indent (or min-indent 0))
  (map (fn [ln]
         (if (>= (length ln) indent)
           (string/slice ln indent)
           (string/trim ln)))
       lines))

(defn- format-doc-body
  "Clean RFC 145 docstring body and demote `# Type` headings to `#### Type`."
  [raw-body]
  (def raw-lines (string/split "\n" raw-body))
  (def cleaned
    (map (fn [ln]
           (def s (string/trimr ln "\r"))
           (def tl (string/triml s " \t"))
           (if (and (string/has-prefix? "*" tl)
                    (or (= (length tl) 1)
                        (= (get tl 1) (chr " "))))
             (if (= (length tl) 1) "" (string/slice tl 2))
             s))
         raw-lines))
  (def dedented (strip-common-indent cleaned))
  (var in-fence false)
  (var fence-mk "")
  (def out-lines @[])
  (each raw-ln dedented
    (def ln (string/trimr raw-ln))
    (def tln (string/triml ln))
    (cond
      (or (string/has-prefix? "```" tln) (string/has-prefix? "~~~" tln))
      (do
        (def mk (string/slice tln 0 3))
        (if (not in-fence)
          (do (set in-fence true) (set fence-mk mk))
          (when (= mk fence-mk)
            (set in-fence false)
            (set fence-mk "")))
        (array/push out-lines ln))

      (and (not in-fence) (string/has-prefix? "# " tln))
      (array/push out-lines (string "#### " (string/slice tln 2)))

      (array/push out-lines ln)))
  (string/trim (string/join out-lines "\n")))

(defn- skip-trivia
  [src pos]
  (def len (length src))
  (var i pos)
  (var keep true)
  (while (and (< i len) keep)
    (def b (get src i))
    (cond
      (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\r")) (= b (chr "\n")))
      (++ i)

      (= b (chr "#"))
      (while (and (< i len) (not= (get src i) (chr "\n")))
        (++ i))

      (and (<= (+ i 2) len)
           (= (string/slice src i (+ i 2)) "/*")
           (or (= (+ i 2) len)
               (not= (get src (+ i 2)) (chr "*"))
               (and (<= (+ i 4) len) (= (string/slice src i (+ i 4)) "/**/"))))
      (do
        (+= i 2)
        (while (and (< (+ i 1) len) (not= (string/slice src i (+ i 2)) "*/"))
          (++ i))
        (when (<= (+ i 2) len) (+= i 2)))

      (set keep false)))
  i)

(defn- detect-attached-symbol
  "Extract the Nix binding name attached after `after-pos`, or `:module` for top-level expressions."
  [src after-pos doc-idx]
  (def len (length src))
  (def next-i (skip-trivia src after-pos))
  (when (>= next-i len)
    (break ":eof"))
  (def b (get src next-i))
  (if (ident-char? b)
    (do
      (var end-id next-i)
      (while (and (< end-id len) (ident-char? (get src end-id)))
        (++ end-id))
      (def word (string/slice src next-i end-id))
      # Check if followed by `=` (binding) vs module expression (`let`, `import`, `mkVm`, etc.)
      (def eq-pos (skip-trivia src end-id))
      (if (and (< eq-pos len) (= (get src eq-pos) (chr "=")))
        word
        (if (= doc-idx 0) ":module" word)))
    (if (= doc-idx 0) ":module" ":expr")))

(defn extract-file-docs
  "Extract ordered `{:symbol ... :line ... :body ...}` entries from a Nix file."
  [abs-path]
  (def src (slurp abs-path))
  (def len (length src))
  (var i 0)
  (var line 1)
  (def entries @[])
  (def mode-stack @[:code])

  (defn cur-mode [] (last mode-stack))
  (defn adv []
    (when (= (get src i) (chr "\n")) (++ line))
    (++ i))

  (while (< i len)
    (case (cur-mode)
      :code
      (do
        (def b (get src i))
        (cond
          (= b (chr "#"))
          (while (and (< i len) (not= (get src i) (chr "\n")))
            (++ i))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "/*"))
          (do
            (def start-line line)
            (def is-doc
              (and (<= (+ i 3) len)
                   (= (get src (+ i 2)) (chr "*"))
                   (not (and (<= (+ i 4) len) (= (get src (+ i 3)) (chr "/"))))))
            (def body-start (if is-doc (+ i 3) (+ i 2)))
            (set i body-start)
            (var closed false)
            (var body-end len)
            (while (and (< (+ i 1) len) (not closed))
              (if (= (string/slice src i (+ i 2)) "*/")
                (do
                  (set body-end i)
                  (+= i 2)
                  (set closed true))
                (adv)))
            (when (and is-doc closed)
              (def raw-body (string/slice src body-start body-end))
              (def sym (detect-attached-symbol src i (length entries)))
              (array/push entries
                {:symbol sym
                 :line start-line
                 :body (format-doc-body raw-body)})))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "''"))
          (do (+= i 2) (array/push mode-stack :indented))

          (= b (chr "\""))
          (do (++ i) (array/push mode-stack :dquote))

          (= b (chr "{"))
          (do
            (when (> (length mode-stack) 1)
              (array/push mode-stack :brace))
            (++ i))

          (= b (chr "}"))
          (do
            (when (> (length mode-stack) 1)
              (array/pop mode-stack))
            (++ i))

          (adv)))

      :brace
      (do
        (def b (get src i))
        (cond
          (= b (chr "#"))
          (while (and (< i len) (not= (get src i) (chr "\n"))) (++ i))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "/*"))
          (do
            (+= i 2)
            (while (and (< (+ i 1) len) (not= (string/slice src i (+ i 2)) "*/")) (adv))
            (when (<= (+ i 2) len) (+= i 2)))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "''"))
          (do (+= i 2) (array/push mode-stack :indented))

          (= b (chr "\""))
          (do (++ i) (array/push mode-stack :dquote))

          (= b (chr "{"))
          (do (array/push mode-stack :brace) (++ i))

          (= b (chr "}"))
          (do (array/pop mode-stack) (++ i))

          (adv)))

      :dquote
      (do
        (def b (get src i))
        (cond
          (and (= b (chr "\\")) (< (+ i 1) len))
          (do (adv) (adv))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "${"))
          (do (+= i 2) (array/push mode-stack :brace))

          (= b (chr "\""))
          (do (++ i) (array/pop mode-stack))

          (adv)))

      :indented
      (cond
        (and (<= (+ i 4) len) (= (string/slice src i (+ i 3)) "''\\"))
        (do (adv) (adv) (adv) (adv))

        (and (<= (+ i 3) len)
             (or (= (string/slice src i (+ i 3)) "'''")
                 (= (string/slice src i (+ i 3)) "''$")))
        (do (adv) (adv) (adv))

        (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "${"))
        (do (+= i 2) (array/push mode-stack :brace))

        (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "''"))
        (do (+= i 2) (array/pop mode-stack))

        (adv))))
  entries)

(defn- render-markdown-section
  [title intro repo-root rel-files]
  (def buf @"")
  (buffer/push-string buf "# " title "\n\n" intro "\n\n")
  (buffer/push-string buf "## Files Covered\n\n")
  (each rel rel-files
    (buffer/push-string buf "- `" rel "`\n"))
  (buffer/push-string buf "\n---\n\n")

  (var count 0)
  (each rel rel-files
    (def abs (common/path-join repo-root rel))
    (def entries (extract-file-docs abs))
    (+= count (length entries))
    (buffer/push-string buf "## `" rel "`\n\n")
    (each e entries
      (def sym (get e :symbol))
      (if (= sym ":module")
        (buffer/push-string buf (get e :body) "\n\n")
        (do
          (buffer/push-string buf "### `" sym "` *(line " (string (get e :line)) ")*\n\n")
          (buffer/push-string buf (get e :body) "\n\n"))))
    (buffer/push-string buf "---\n\n"))
  {:markdown (string buf) :count count})

(defn- mkdir-p
  [dir-path]
  (def abs? (string/has-prefix? "/" dir-path))
  (var cur (if abs? "/" ""))
  (each seg (string/split "/" dir-path)
    (when (not= seg "")
      (set cur (if (or (= cur "") (= cur "/"))
                 (string cur seg)
                 (string cur "/" seg)))
      (when (not (common/dir-exists? cur))
        (os/mkdir cur)))))

(defn generate-api-docs
  "Render `lib.md`, `guests.md`, and `modules.md` into `out-dir`."
  [repo-root out-dir]
  (mkdir-p out-dir)

  (def lib-files
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (string/has-prefix? "lib/" rel)
             (string/has-suffix? ".nix" rel)))))

  (def guest-files
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (string/has-prefix? "guests/" rel)
             (string/has-suffix? ".nix" rel)))))

  (def module-files
    (common/walk-files repo-root
      (fn [rel _abs]
        (or (= rel "kikko.nix")
            (= rel "configuration.nix")
            (= rel "disko-config.nix")
            (and (string/has-prefix? "pkgs/" rel)
                 (string/has-suffix? ".nix" rel))
            (and (string/has-prefix? "modules/" rel)
                 (string/has-suffix? ".nix" rel))))))

  (def lib-doc
    (render-markdown-section
      "Kikko Combinator Engine & Mixins API (`./lib/`)"
      "Offline API reference compiled directly from RFC 145 (`/** ... */`) docstrings across Kikko's pure-Nix combinator engine, mixins, templates, and fleet presets."
      repo-root lib-files))

  (def guests-doc
    (render-markdown-section
      "Kikko Auto-Discovered Guest VM Blueprints (`./guests/`)"
      "Offline catalog compiled from RFC 145 (`/** ... */`) docstrings across `./guests/default.nix` and every `./guests/<name>/default.nix` Guest and App VM blueprint."
      repo-root guest-files))

  (def modules-doc
    (render-markdown-section
      "Kikko Workstation & NixOS Modules API (`./kikko.nix` & `./modules/`)"
      "Offline reference compiled from RFC 145 (`/** ... */`) docstrings across `kikko.nix`, `configuration.nix`, `disko-config.nix`, and `./modules/{cli,host,guest,iso,kernel,microvm,options}`."
      repo-root module-files))

  (def lib-out (common/path-join out-dir "lib.md"))
  (def guests-out (common/path-join out-dir "guests.md"))
  (def modules-out (common/path-join out-dir "modules.md"))

  (spit lib-out (get lib-doc :markdown))
  (spit guests-out (get guests-doc :markdown))
  (spit modules-out (get modules-doc :markdown))

  {:ok true
   :total-docs (+ (get lib-doc :count) (get guests-doc :count) (get modules-doc :count))
   :files [lib-out guests-out modules-out]})

(defn main
  [& args]
  (var repo-root nil)
  (var out-dir "/tmp/kikko-api-docs")
  (var idx 1)
  (while (< idx (length args))
    (def a (get args idx))
    (cond
      (= a "--repo-root")
      (do
        (++ idx)
        (when (>= idx (length args))
          (eprint "gen-api-docs: --repo-root requires a directory argument")
          (os/exit 2))
        (set repo-root (get args idx)))

      (string/has-prefix? "--repo-root=" a)
      (set repo-root (string/slice a (length "--repo-root=")))

      (set out-dir a))
    (++ idx))
  (when (nil? repo-root)
    (set repo-root (common/find-repo-root)))
  (def res (generate-api-docs repo-root out-dir))
  (print (string "[PASS] api-docs: generated lib.md, guests.md, and modules.md ("
                 (get res :total-docs) " RFC 145 docstrings) in " out-dir)))
