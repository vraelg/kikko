#!/usr/bin/env janet
# scripts/check-gomplate.janet
# Fast offline Gomplate (`<% ... %>`) template & context-key parity verifier across:
#   - `resources/etc/**/*.tmpl`      -> `kikko.host.etcGomplateContext`
#   - `resources/dotfiles/**/*.tmpl` -> `kikko.host.mkDotfilesGomplateContext`
#   - `resources/docs/**/*.tmpl`     -> `kikko.host.mkDocsGomplateContext`
#
# Verifies:
#   1. Balanced `<% ... %>` delimiters (zero unclosed `<%` or stray `%>`)
#   2. Balanced `if` / `else if` / `else` / `range` / `with` / `define` / `end` blocks
#   3. Every `.field` / `.nested.field` / `$.field` reference resolves against the live
#      Nix-evaluated `gomplate` context (`--missing-key error` parity without needing a Nix build)
#   4. Optional live `gomplate` binary rendering of `resources/etc` & `resources/docs` when installed

(import ./lib/common)
(import ./lib/json)

(def- missing-sentinel :__kikko_gomplate_missing__)

(defn- map-like?
  [v]
  (or (table? v) (struct? v)))

(defn- strip-quoted-literals
  "Replace double-quoted and backtick-quoted string literals with spaces so dots inside strings are ignored."
  [expr]
  (def out @"")
  (def n (length expr))
  (var i 0)
  (while (< i n)
    (def b (get expr i))
    (cond
      (= b (chr "\""))
      (do
        (buffer/push-byte out (chr " "))
        (++ i)
        (while (and (< i n) (not= (get expr i) (chr "\"")))
          (when (and (= (get expr i) (chr "\\")) (< (+ i 1) n))
            (buffer/push-byte out (chr " "))
            (++ i))
          (buffer/push-byte out (chr " "))
          (++ i))
        (when (< i n)
          (buffer/push-byte out (chr " "))
          (++ i)))

      (= b (chr "`"))
      (do
        (buffer/push-byte out (chr " "))
        (++ i)
        (while (and (< i n) (not= (get expr i) (chr "`")))
          (buffer/push-byte out (chr " "))
          (++ i))
        (when (< i n)
          (buffer/push-byte out (chr " "))
          (++ i)))

      (do
        (buffer/push-byte out b)
        (++ i))))
  (string out))

(defn- extract-dot-paths
  "Extract `{:root? bool :segments [...] :raw str}` references from a Gomplate expression."
  [raw-expr]
  (def cleaned
    (->> (strip-quoted-literals raw-expr)
         (string/replace-all "\t" " ")
         (string/replace-all "\n" " ")
         (string/replace-all "\r" " ")
         (string/replace-all "(" " ")
         (string/replace-all ")" " ")
         (string/replace-all "|" " ")))
  (def refs @[])
  (each tok (string/split " " cleaned)
    (def t (string/trim tok))
    (cond
      (or (= t "") (= t ".") (= t "$"))
      nil

      (string/has-prefix? "$." t)
      (let [rest (string/slice t 2)
            segs (filter |(not= $ "") (string/split "." rest))]
        (when (> (length segs) 0)
          (array/push refs {:root? true :segments segs :raw t})))

      (string/has-prefix? "." t)
      (let [rest (string/slice t 1)
            segs (filter |(not= $ "") (string/split "." rest))]
        (when (> (length segs) 0)
          (array/push refs {:root? false :segments segs :raw t})))))
  refs)

(defn- lookup-ctx-path
  "Resolve `segments` inside `ctx`, returning `[:ok val]` or `[:err missing-seg]`."
  [ctx segments]
  (var cur ctx)
  (var err-msg nil)
  (each seg segments
    (if (not (map-like? cur))
      (do
        (set err-msg (string "cannot index '" seg "' on non-map value"))
        (break))
      (let [v (get cur seg missing-sentinel)]
        (if (= v missing-sentinel)
          (do
            (set err-msg (string "missing context key '" seg "'"))
            (break))
          (set cur v)))))
  (if err-msg
    [:err err-msg]
    [:ok cur]))

(defn- sample-range-element
  [raw-path val]
  (cond
    (and (indexed? val) (> (length val) 0))
    (get val 0)

    (string/has-suffix? "extraShares" raw-path)
    {"hostPath" "/data" "guestMountPoint" "/mnt/data" "readOnly" true}

    (string/has-suffix? "appVms" raw-path)
    {"shortAlias" "firefox" "appKey" "app-firefox" "description" "Firefox" "networkMode" "slirp"}

    (string/has-suffix? "gpus" raw-path)
    {"vendor" "Intel" "model" "UHD Graphics" "driver" "i915" "busId" "0000:00:02.0" "primeBusId" "PCI:0:2:0" "vendorClass" "intel"}

    (string/has-suffix? "blockDevices" raw-path)
    {"vendor" "NVMe" "model" "SSD" "driver" "nvme"}

    (map-like? val)
    val

    {}))

(defn- count-newlines
  [s start end]
  (var nl 0)
  (for i start end
    (when (= (get s i) (chr "\n"))
      (++ nl)))
  nl)

(defn check-template-text
  "Validate a single Gomplate `.tmpl` string against `root-ctx`, appending diagnostics to `errors`."
  [rel src root-ctx errors]
  (def n (length src))
  (var pos 0)
  (var line 1)
  (def block-stack @[])

  (defn cur-ctx []
    (if (= (length block-stack) 0)
      root-ctx
      (get (array/peek block-stack) :ctx)))

  (defn validate-expr [expr tag-line]
    (each r (extract-dot-paths expr)
      (def target-ctx (if (get r :root?) root-ctx (cur-ctx)))
      (def [st detail] (lookup-ctx-path target-ctx (get r :segments)))
      (when (= st :err)
        (array/push errors
          (string rel ":" tag-line ": `" (get r :raw) "` -> " detail)))))

  (while (< pos n)
    (def next-open (string/find "<%" src pos))
    (def stray-close (string/find "%>" src pos))
    (when (and stray-close (or (nil? next-open) (< stray-close next-open)))
      (def err-line (+ line (count-newlines src pos stray-close)))
      (array/push errors (string rel ":" err-line ": stray `%>` without matching `<%`"))
      (break))
    (when (nil? next-open)
      (break))

    (+= line (count-newlines src pos next-open))
    (def tag-line line)
    (def close-pos (string/find "%>" src (+ next-open 2)))
    (when (nil? close-pos)
      (array/push errors (string rel ":" tag-line ": unclosed `<%` delimiter"))
      (break))

    (var inner (string/slice src (+ next-open 2) close-pos))
    (+= line (count-newlines src next-open (+ close-pos 2)))
    (set pos (+ close-pos 2))

    (when (string/has-prefix? "-" inner)
      (set inner (string/slice inner 1)))
    (when (string/has-suffix? "-" inner)
      (set inner (string/slice inner 0 (- (length inner) 1))))
    (set inner (string/trim inner))

    (cond
      (or (= inner "")
          (and (string/has-prefix? "/*" inner) (string/has-suffix? "*/" inner)))
      nil

      (or (= inner "end") (string/has-prefix? "end " inner))
      (if (= (length block-stack) 0)
        (array/push errors (string rel ":" tag-line ": unmatched `<% end %>`"))
        (array/pop block-stack))

      (or (= inner "else") (string/has-prefix? "else " inner))
      (if (= (length block-stack) 0)
        (array/push errors (string rel ":" tag-line ": `<% " inner " %>` outside `if`/`range`/`with` block"))
        (let [top (array/peek block-stack)
              rest (string/trim (string/slice inner 4))]
          (if (string/has-prefix? "if " rest)
            (if (get top :in-else)
              (array/push errors (string rel ":" tag-line ": `else if` cannot follow plain `else`"))
              (do
                (put top :ctx (get top :parent-ctx))
                (validate-expr (string/slice rest 3) tag-line)))
            (if (get top :in-else)
              (array/push errors (string rel ":" tag-line ": duplicate `<% else %>` in block opened at line " (get top :line)))
              (do
                (put top :in-else true)
                (put top :ctx (get top :parent-ctx)))))))

      (string/has-prefix? "if " inner)
      (let [pctx (cur-ctx)]
        (validate-expr (string/slice inner 3) tag-line)
        (array/push block-stack @{:kind :if :line tag-line :parent-ctx pctx :ctx pctx :in-else false}))

      (string/has-prefix? "range " inner)
      (let [pctx (cur-ctx)
            rhs-raw (string/trim (string/slice inner 6))
            assign-idx (string/find ":=" rhs-raw)
            target-expr (if assign-idx (string/trim (string/slice rhs-raw (+ assign-idx 2))) rhs-raw)
            refs (extract-dot-paths target-expr)]
        (validate-expr target-expr tag-line)
        (var elem-ctx pctx)
        (when (> (length refs) 0)
          (def r0 (get refs 0))
          (def base (if (get r0 :root?) root-ctx pctx))
          (def [st val] (lookup-ctx-path base (get r0 :segments)))
          (when (= st :ok)
            (set elem-ctx (sample-range-element (get r0 :raw) val))))
        (array/push block-stack @{:kind :range :line tag-line :parent-ctx pctx :ctx elem-ctx :in-else false}))

      (string/has-prefix? "with " inner)
      (let [pctx (cur-ctx)
            target-expr (string/trim (string/slice inner 5))
            refs (extract-dot-paths target-expr)]
        (validate-expr target-expr tag-line)
        (var sub-ctx pctx)
        (when (> (length refs) 0)
          (def r0 (get refs 0))
          (def base (if (get r0 :root?) root-ctx pctx))
          (def [st val] (lookup-ctx-path base (get r0 :segments)))
          (when (= st :ok)
            (set sub-ctx val)))
        (array/push block-stack @{:kind :with :line tag-line :parent-ctx pctx :ctx sub-ctx :in-else false}))

      (or (string/has-prefix? "define " inner) (string/has-prefix? "block " inner))
      (let [pctx (cur-ctx)]
        (validate-expr inner tag-line)
        (array/push block-stack @{:kind :define :line tag-line :parent-ctx pctx :ctx pctx :in-else false}))

      (validate-expr inner tag-line)))

  (each unclosed block-stack
    (array/push errors
      (string rel ":" (get unclosed :line) ": unclosed `<% " (get unclosed :kind) " %>` block (missing `<% end %>`)"))))

(defn- eval-gomplate-contexts
  [repo-root]
  (def store-args (common/nix-store-args))
  (def expr (string "(import " (common/path-join repo-root "tests/eval.nix") " {}).gomplateContexts"))
  (def argv (array/concat @["nix-instantiate"] store-args @["--eval" "--strict" "--json" "-E" expr]))
  (def res (common/run-proc argv :cwd repo-root))
  (when (not= (get res :exit-code) 0)
    (error (string "failed to evaluate tests/eval.nix gomplateContexts:\n" (get res :stderr))))
  (json/decode (get res :stdout)))

(defn check-repo-gomplate
  [repo-root &named contexts]
  (def errors @[])
  (def ctxs (or contexts (eval-gomplate-contexts repo-root)))
  (def etc-ctx           (get ctxs "etc" {}))
  (def dotfiles-ctx      (get ctxs "dotfiles" {}))
  (def dotfiles-host-ctx (get ctxs "dotfilesHost"))
  (def docs-ctx          (get ctxs "docs" {}))
  (def docs-guest-ctx    (get ctxs "docsGuest"))

  (def tmpl-files
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (string/has-prefix? "resources/" rel)
             (string/has-suffix? ".tmpl" rel)))))

  (each rel tmpl-files
    (def src (slurp (common/path-join repo-root rel)))
    (def root-ctx
      (cond
        (string/has-prefix? "resources/etc/" rel)      etc-ctx
        (string/has-prefix? "resources/dotfiles/" rel) dotfiles-ctx
        (string/has-prefix? "resources/docs/" rel)     docs-ctx
        etc-ctx))
    (check-template-text rel src root-ctx errors))

  # Optional live `gomplate` CLI verification across `resources/{etc,dotfiles,docs}` (both Host & Guest contexts)
  (when-let [gomplate-bin (common/which "gomplate")]
    (def tmp-tag (string "/tmp/kikko-check-gomplate-" (common/unique-tmp-tag)))
    (def json-tmp (string tmp-tag ".json"))
    (def out-tmp  (string tmp-tag ".out"))
    (def render-matrix
      @[["resources/etc/" etc-ctx "etc"]
        ["resources/dotfiles/" dotfiles-ctx "dotfiles-guest"]
        ["resources/docs/" docs-ctx "docs-host"]])
    (when dotfiles-host-ctx
      (array/push render-matrix ["resources/dotfiles/" dotfiles-host-ctx "dotfiles-host"]))
    (when docs-guest-ctx
      (array/push render-matrix ["resources/docs/" docs-guest-ctx "docs-guest"]))
    (defer (do
             (try (os/rm json-tmp) ([_] nil))
             (try (os/rm out-tmp) ([_] nil)))
      (each [prefix ctx ctx-label] render-matrix
        (spit json-tmp (json/encode ctx))
        (each rel (filter |(string/has-prefix? prefix $) tmpl-files)
          # Guest-only editor templates (`nvim/`, `helix/`, `herdr/`) rely on Guest pluginPackPath/helix/languages
          (when (not (and (= ctx-label "dotfiles-host")
                          (or (string/has-prefix? "resources/dotfiles/nvim/" rel)
                              (string/has-prefix? "resources/dotfiles/helix/" rel)
                              (string/has-prefix? "resources/dotfiles/herdr/" rel))))
            (def abs (common/path-join repo-root rel))
            (def r
              (common/run-proc
                [gomplate-bin
                 "--left-delim" "<%"
                 "--right-delim" "%>"
                 "--missing-key" "error"
                 "--context" (string ".=file://" json-tmp "?type=application/json")
                 "--file" abs
                 "--out" out-tmp]
                :cwd repo-root))
            (when (not= (get r :exit-code) 0)
              (array/push errors
                (string rel " (" ctx-label "): gomplate render failed:\n" (string/trim (get r :stderr))))))))
      # Also render RECOVERY.md.tmpl with LVM enabled and assert zero leaked Nix `''${` escapes
      (def recovery-abs (common/path-join repo-root "resources/docs/RECOVERY.md.tmpl"))
      (when (common/file-exists? recovery-abs)
        (def lvm-summary (merge (or (get docs-ctx "storageSummary") {}) {"lvm" true "filesystem" "ext4"}))
        (def lvm-ctx (merge docs-ctx {"storageSummary" lvm-summary}))
        (spit json-tmp (json/encode lvm-ctx))
        (def rr
          (common/run-proc
            [gomplate-bin
             "--left-delim" "<%"
             "--right-delim" "%>"
             "--missing-key" "error"
             "--context" (string ".=file://" json-tmp "?type=application/json")
             "--file" recovery-abs
             "--out" out-tmp]
            :cwd repo-root))
        (if (not= (get rr :exit-code) 0)
          (array/push errors
            (string "resources/docs/RECOVERY.md.tmpl (lvm=true): gomplate render failed:\n"
                    (string/trim (get rr :stderr))))
          (when (truthy? (string/find "''${" (slurp out-tmp)))
            (array/push errors
              "resources/docs/RECOVERY.md.tmpl (lvm=true): leaked literal `''${` Nix escape in rendered shell block"))))))

  {:ok (= (length errors) 0)
   :tmpl-count (length tmpl-files)
   :errors errors})

(defn self-test
  []
  (def errs @[])
  (check-template-text "ok.tmpl"
    "Port <% .sshPort %>\n<%- if .pam.sshUsePam %>yes<%- else %>no<%- end %>\n<% range .vms %><% .id %>@<% $.hostName %><% end %>"
    {"sshPort" 22 "hostName" "kikko" "pam" {"sshUsePam" false} "vms" @[{"id" "sandbox.alpha"}]}
    errs)
  (assert (= (length errs) 0) (string "expected 0 errors on valid template, got: " (describe errs)))

  (def bad-errs @[])
  (check-template-text "bad.tmpl" "<% .missingKey %>\n<% if .sshPort %>unclosed" {"sshPort" 22} bad-errs)
  (assert (= (length bad-errs) 2) "expected missing key + unclosed if errors")
  0)

(defn main
  [& args]
  (when (= (get args 1) "--self-test")
    (os/exit (self-test)))
  (def repo-root (common/find-repo-root))
  (def res (check-repo-gomplate repo-root))
  (if (get res :ok)
    (do
      (print (string "[PASS] gomplate: verified all " (get res :tmpl-count)
                     " .tmpl files across resources/{etc,dotfiles,docs}."))
      (os/exit 0))
    (do
      (each err (get res :errors)
        (eprint "gomplate error: " err))
      (os/exit 1))))
