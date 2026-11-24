#!/usr/bin/env janet
# scripts/check-nixdoc.janet
# Lexical RFC 145 (`/** ... */`) docstring & attachment verifier for Kikko Nix files.
# Dual-mode: importable as a fast in-process module by hooks, or runnable as a CLI script.

(import ./lib/common)

(def- valid-rfc145-headings
  {"# Type" true
   "# Inputs" true
   "# Arguments" true
   "# Examples" true
   "# Example" true
   "# Notes" true
   "# Note" true
   "# Warning" true
   "# Warnings" true
   "# Deprecated" true})

(defn- ident-char?
  [b]
  (or (and (>= b (chr "a")) (<= b (chr "z")))
      (and (>= b (chr "A")) (<= b (chr "Z")))
      (and (>= b (chr "0")) (<= b (chr "9")))
      (= b (chr "_"))
      (= b (chr "-"))
      (= b (chr "'"))))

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

(defn- validate-doc-body
  "Validate RFC 145 markdown structure inside a single `/** ... */` comment body."
  [rel-path start-line raw-body errors]
  (def raw-lines (string/split "\n" raw-body))
  # Trim leading/trailing empty lines and optional leading ` * ` prefixes
  (def cleaned
    (map (fn [ln]
           (def s (string/trimr ln "\r"))
           (def trimmed-l (string/triml s " \t"))
           (if (and (string/has-prefix? "*" trimmed-l)
                    (or (= (length trimmed-l) 1)
                        (= (get trimmed-l 1) (chr " "))))
             (if (= (length trimmed-l) 1) "" (string/slice trimmed-l 2))
             s))
         raw-lines))
  (def dedented (strip-common-indent cleaned))
  (def full-trimmed (string/trim (string/join dedented "\n")))
  (when (= full-trimmed "")
    (array/push errors
      (string rel-path ":" start-line ": empty `/** ... */` docstring"))
    (break))

  (var in-fence false)
  (var fence-marker "")
  (for idx 0 (length dedented)
    (def ln (string/trimr (get dedented idx)))
    (def tln (string/triml ln))
    (cond
      (or (string/has-prefix? "```" tln) (string/has-prefix? "~~~" tln))
      (do
        (def mk (string/slice tln 0 3))
        (if (not in-fence)
          (do (set in-fence true) (set fence-marker mk))
          (when (= mk fence-marker)
            (set in-fence false)
            (set fence-marker ""))))

      (and (not in-fence) (string/has-prefix? "#" tln))
      (when (not (get valid-rfc145-headings (string/trim tln)))
        (array/push errors
          (string rel-path ":" (+ start-line idx)
                  ": unrecognized RFC 145 heading `" (string/trim tln)
                  "` (expected one of: # Type, # Inputs, # Arguments, # Examples, # Notes, # Warning, # Deprecated)")))))

  (when in-fence
    (array/push errors
      (string rel-path ":" start-line ": unclosed code fence (" fence-marker ") inside `/** ... */` docstring"))))

(defn- skip-trivia-after-doc
  "Advance past whitespace, `#` line comments, and regular `/* ... */` comments after a docblock."
  [src pos]
  (def len (length src))
  (var i pos)
  (var keep-going true)
  (while (and (< i len) keep-going)
    (def b (get src i))
    (cond
      (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\r")) (= b (chr "\n")))
      (++ i)

      (= b (chr "#"))
      (do
        (while (and (< i len) (not= (get src i) (chr "\n")))
          (++ i)))

      # Non-doc block comment `/* ... */` (but NOT another `/**` doc comment!)
      (and (<= (+ i 2) len)
           (= (string/slice src i (+ i 2)) "/*")
           (or (= (+ i 2) len)
               (not= (get src (+ i 2)) (chr "*"))
               (and (<= (+ i 4) len) (= (string/slice src i (+ i 4)) "/**/"))))
      (do
        (+= i 2)
        (while (and (< (+ i 1) len)
                    (not= (string/slice src i (+ i 2)) "*/"))
          (++ i))
        (when (<= (+ i 2) len) (+= i 2)))

      (set keep-going false)))
  i)

(defn- check-doc-attachment
  "Ensure a `/** ... */` comment is immediately attached to a valid Nix binding or module expression."
  [rel-path start-line src after-pos errors]
  (def len (length src))
  (def next-i (skip-trivia-after-doc src after-pos))
  (when (>= next-i len)
    (array/push errors
      (string rel-path ":" start-line ": orphaned `/** ... */` docstring at end of file"))
    (break))

  (when (and (<= (+ next-i 3) len)
             (= (string/slice src next-i (+ next-i 3)) "/**"))
    (array/push errors
      (string rel-path ":" start-line ": orphaned `/** ... */` docstring immediately followed by another `/**` docstring"))
    (break))

  (def b (get src next-i))
  (when (or (= b (chr "}")) (= b (chr "]")) (= b (chr ")")) (= b (chr ";")))
    (array/push errors
      (string rel-path ":" start-line
              ": orphaned `/** ... */` docstring before closing `" (string/from-bytes b) "`"))
    (break))

  # Check reserved keywords that cannot be documented binding names (`in`, `then`, `else`)
  (when (ident-char? b)
    (var end-id next-i)
    (while (and (< end-id len) (ident-char? (get src end-id)))
      (++ end-id))
    (def word (string/slice src next-i end-id))
    (when (or (= word "in") (= word "then") (= word "else"))
      (array/push errors
        (string rel-path ":" start-line
                ": orphaned `/** ... */` docstring before keyword `" word "`")))))

(defn check-nix-source
  "Lex a Nix source string and validate all RFC 145 `/** ... */` docstrings."
  [rel-path src &named require-module-doc]
  (default require-module-doc (not= rel-path "flake.nix"))
  (def errors @[])
  (def len (length src))
  (var i 0)
  (var line 1)
  (var doc-count 0)
  # Stack of active string contexts (`:dquote` or `:indented`) and brace depths inside `${...}`
  (def mode-stack @[:code])

  (defn cur-mode [] (last mode-stack))
  (defn advance-one []
    (when (= (get src i) (chr "\n")) (++ line))
    (++ i))

  (while (< i len)
    (case (cur-mode)
      :code
      (do
        (def b (get src i))
        (cond
          # Line comment `# ...`
          (= b (chr "#"))
          (while (and (< i len) (not= (get src i) (chr "\n")))
            (++ i))

          # Block or doc comment `/* ... */`
          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "/*"))
          (do
            (def start-line line)
            (def is-doc
              (and (<= (+ i 3) len)
                   (= (get src (+ i 2)) (chr "*"))
                   # `/**/` empty comment is not a doc comment
                   (not (and (<= (+ i 4) len) (= (get src (+ i 3)) (chr "/"))))))
            (def body-start (if is-doc (+ i 3) (+ i 2)))
            (+= i (if is-doc 3 2))
            (var closed false)
            (var body-end i)
            (while (and (< (+ i 1) len) (not closed))
              (if (= (string/slice src i (+ i 2)) "*/")
                (do
                  (set body-end i)
                  (+= i 2)
                  (set closed true))
                (advance-one)))
            (if (not closed)
              (do
                (array/push errors (string rel-path ":" start-line ": unterminated `/*` block comment"))
                (set i len))
              (when is-doc
                (++ doc-count)
                (validate-doc-body rel-path start-line (string/slice src body-start body-end) errors)
                (check-doc-attachment rel-path start-line src i errors))))

          # Indented string `''...''`
          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "''"))
          (do
            (+= i 2)
            (array/push mode-stack :indented))

          # Double-quoted string `"..."`
          (= b (chr "\""))
          (do
            (++ i)
            (array/push mode-stack :dquote))

          # Braces inside `${...}` interpolation
          (= b (chr "{"))
          (do
            (when (> (length mode-stack) 1)
              (array/push mode-stack :brace))
            (++ i))

          (= b (chr "}"))
          (do
            (when (and (> (length mode-stack) 1)
                       (or (= (cur-mode) :code) (= (cur-mode) :brace)))
              (array/pop mode-stack))
            (++ i))

          (advance-one)))

      :brace
      (do
        # Inside nested `{ ... }` within `${ ... }`; reuse `:code` rules by treating `:brace` like `:code`
        (def b (get src i))
        (cond
          (= b (chr "#"))
          (while (and (< i len) (not= (get src i) (chr "\n")))
            (++ i))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "/*"))
          (do
            (+= i 2)
            (while (and (< (+ i 1) len) (not= (string/slice src i (+ i 2)) "*/"))
              (advance-one))
            (when (<= (+ i 2) len) (+= i 2)))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "''"))
          (do (+= i 2) (array/push mode-stack :indented))

          (= b (chr "\""))
          (do (++ i) (array/push mode-stack :dquote))

          (= b (chr "{"))
          (do (array/push mode-stack :brace) (++ i))

          (= b (chr "}"))
          (do (array/pop mode-stack) (++ i))

          (advance-one)))

      :dquote
      (do
        (def b (get src i))
        (cond
          (= b (chr "\\"))
          (do
            (advance-one)
            (when (< i len) (advance-one)))

          (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "${"))
          (do
            (+= i 2)
            (array/push mode-stack :code))

          (= b (chr "\""))
          (do
            (++ i)
            (array/pop mode-stack))

          (advance-one)))

      :indented
      (cond
        # Escaped `'''` or `''$`
        (and (<= (+ i 3) len)
             (or (= (string/slice src i (+ i 3)) "'''")
                 (= (string/slice src i (+ i 3)) "''$")))
        (+= i 3)

        # Escaped `''\x`
        (and (<= (+ i 3) len) (= (string/slice src i (+ i 3)) "''\\"))
        (do
          (+= i 3)
          (when (< i len) (advance-one)))

        # Interpolation `${`
        (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "${"))
        (do
          (+= i 2)
          (array/push mode-stack :code))

        # Closing `''`
        (and (<= (+ i 2) len) (= (string/slice src i (+ i 2)) "''"))
        (do
          (+= i 2)
          (array/pop mode-stack))

        (advance-one))))

  (when (and require-module-doc (= doc-count 0))
    (array/push errors
      (string rel-path ":1: missing RFC 145 `/** ... */` module docstring")))

  {:ok (= (length errors) 0)
   :doc-count doc-count
   :errors errors})

(defn check-repo-nixdoc
  "Validate RFC 145 `nixdoc` comments across all `.nix` files in `repo-root`."
  [repo-root &opt target-rel-files]
  (def nix-files
    (or target-rel-files
        (common/walk-files repo-root
          (fn [rel _abs] (string/has-suffix? ".nix" rel)))))
  (var total-docs 0)
  (def all-errors @[])
  (each rel nix-files
    (def abs (common/path-join repo-root rel))
    (def res (check-nix-source rel (slurp abs)
               :require-module-doc (not= rel "flake.nix")))
    (+= total-docs (get res :doc-count))
    (each err (get res :errors)
      (array/push all-errors err)))
  {:ok (= (length all-errors) 0)
   :file-count (length nix-files)
   :doc-count total-docs
   :errors all-errors})

(defn- normalize-rel-arg
  [repo-root raw]
  (def root-prefix (string (os/realpath repo-root) "/"))
  (var p raw)
  (when (string/has-prefix? root-prefix p)
    (set p (string/slice p (length root-prefix))))
  (while (string/has-prefix? "./" p)
    (set p (string/slice p 2)))
  p)

(defn main
  [& args]
  (def script-dir (if-let [s (first args)] (try (common/parent-dir (os/realpath s)) ([_] nil)) nil))
  (def repo-root (try (common/find-repo-root) ([_] (common/find-repo-root script-dir))))
  (def explicit-files
    (if (> (length args) 1)
      (map |(normalize-rel-arg repo-root $) (slice args 1))
      nil))
  (def res (check-repo-nixdoc repo-root explicit-files))
  (if (get res :ok)
    (do
      (print (string "[PASS] nixdoc: " (get res :doc-count)
                     " docstrings verified across " (get res :file-count) " .nix files."))
      (os/exit 0))
    (do
      (each err (get res :errors)
        (eprint "  [FAIL] " err))
      (eprint (string "[FAIL] nixdoc: " (length (get res :errors)) " error(s) found."))
      (os/exit 1))))
