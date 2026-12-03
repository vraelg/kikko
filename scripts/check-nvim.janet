#!/usr/bin/env janet
# scripts/check-nvim.janet
# Fast lexical Fennel + pure-Nix template schema verifier (and optional headless Neovim smoke test)
# for Kikko's Guest VM Neovim configuration (`resources/dotfiles/nvim/**`).
# Complements Nix build-time AOT `nfnl` + headless `nvim` check (`checks.x86_64-linux.nvim-config`).

(import ./lib/common)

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

(defn- check-fennel-balance
  "Verify balanced (), [], {}, and strings across a Fennel source string."
  [rel-path src errors]
  (def n (length src))
  (def stack @[])
  (var i 0)
  (var line 1)
  (var in-str false)
  (var str-start-line 1)

  (def matching
    {(chr "(") (chr ")")
     (chr "[") (chr "]")
     (chr "{") (chr "}")})

  (while (< i n)
    (def b (get src i))
    (cond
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
  "Ensure every `.languages.<k>`, `.lsp.servers.<k>`, and `.lsp.providers.<k>` in Neovim templates exists in `lib/engine.nix`."
  [rel-path src lang-keys lsp-keys provider-keys errors]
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
        (string rel-path ": unknown `.lsp.providers." k "` (not in `lib/engine.nix` `defaultLspProviders`)")))))

(defn- strip-gomplate-directives
  "Strip `<% ... %>` Gomplate directives for standalone lexical balance checks when `:rendered` is not passed."
  [src]
  (def out @"")
  (var pos 0)
  (def n (length src))
  (while (< pos n)
    (def open (string/find "<%" src pos))
    (if (nil? open)
      (do
        (buffer/push-string out (string/slice src pos))
        (set pos n))
      (do
        (buffer/push-string out (string/slice src pos open))
        (def close (string/find "%>" src (+ open 2)))
        (if (nil? close)
          (set pos n)
          (set pos (+ close 2))))))
  (string out))

(defn check-repo-nvim
  "Validate all Fennel modules and Gomplate template language/LSP keys under `resources/dotfiles/nvim` (verifying `gomplate`-rendered `.fnl.tmpl` outputs when `:rendered` is supplied, and compiling with `fennel --compile` when installed)."
  [repo-root &named rendered]
  (def errors @[])
  (def engine-src (slurp (common/path-join repo-root "lib/engine.nix")))
  (def lang-keys (extract-nix-string-list engine-src "allLanguageKeys"))
  (def lsp-keys (extract-nix-string-list engine-src "allLspServerKeys"))
  (def provider-keys (extract-nix-attr-keys engine-src "defaultLspProviders"))

  (def fnl-files
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (string/has-prefix? "resources/dotfiles/nvim/" rel)
             (or (string/has-suffix? ".fnl" rel)
                 (string/has-suffix? ".fnl.tmpl" rel))))))

  (def fennel-bin (common/which "fennel"))
  (var rendered-count 0)
  (var compiled-count 0)
  (def rendered-lua @{})

  (each rel fnl-files
    (def raw-src (slurp (common/path-join repo-root rel)))
    (def is-tmpl? (string/has-suffix? ".fnl.tmpl" rel))
    (when is-tmpl?
      (check-template-keys rel raw-src lang-keys lsp-keys provider-keys errors))
    (def rendered-key
      (let [sub (string/slice rel (length "resources/dotfiles/"))]
        (if is-tmpl?
          (string/slice sub 0 (- (length sub) 5))
          sub)))
    (def effective-src
      (if is-tmpl?
        (if-let [rtxt (and rendered (get rendered rendered-key))]
          (do (++ rendered-count) rtxt)
          (strip-gomplate-directives raw-src))
        raw-src))
    (when effective-src
      (check-fennel-balance rel effective-src errors)
      (when (and fennel-bin (or (not is-tmpl?) (and rendered (get rendered rendered-key))))
        (def fres (common/run-proc [fennel-bin "--compile" "-"] :stdin-str effective-src :cwd repo-root))
        (if (= (get fres :exit-code) 0)
          (do
            (++ compiled-count)
            (put rendered-lua rel (get fres :stdout)))
          (array/push errors
            (string rel ": `fennel --compile` failed:\n" (string/trim (get fres :stderr))))))))

  (def nvim-bin (common/which "nvim"))
  (when nvim-bin
    (def lua-probe
      (if (> compiled-count 0)
        # Validate every compiled Lua chunk actually parses cleanly inside Neovim's LuaJIT VM
        (let [tmp-dir (string "/tmp/kikko-nvim-check-" (common/unique-tmp-tag))]
          (os/mkdir tmp-dir)
          (var idx 0)
          (eachp [_rel lsrc] rendered-lua
            (++ idx)
            (spit (string tmp-dir "/m" idx ".lua") lsrc))
          tmp-dir)
        nil))
    (defer (when lua-probe
             (try (each f (os/dir lua-probe) (os/rm (string lua-probe "/" f))) ([_] nil))
             (try (os/rmdir lua-probe) ([_] nil)))
      (def lua-cmd
        (if lua-probe
          (string "+lua local ok, err = xpcall(function() "
                  "assert(vim.fn.has('nvim-0.9') == 1, 'nvim >= 0.9 required'); "
                  "for _, p in ipairs(vim.fn.glob('" lua-probe "/*.lua', false, true)) do "
                  "  local fn, lerr = loadfile(p); assert(fn, 'LuaJIT loadfile failed for ' .. p .. ': ' .. tostring(lerr)) "
                  "end; "
                  "assert(vim.v.errmsg == '', vim.v.errmsg) "
                  "end, debug.traceback); "
                  "if ok then vim.cmd('qall!') else io.stderr:write(tostring(err) .. '\\n'); vim.cmd('cquit 1') end")
          "+lua local ok, err = xpcall(function() assert(vim.fn.has('nvim-0.9') == 1, 'nvim >= 0.9 required'); assert(vim.v.errmsg == '', vim.v.errmsg) end, debug.traceback); if ok then vim.cmd('qall!') else io.stderr:write(tostring(err) .. '\\n'); vim.cmd('cquit 1') end"))
      (def res
        (common/run-proc
          [nvim-bin "--headless" "--listen" "" "-u" "NONE" "-i" "NONE" lua-cmd]
          :cwd "/tmp"
          :env {"NVIM_LOG_FILE" "/dev/null"
                "XDG_STATE_HOME" "/tmp"
                "XDG_DATA_HOME" "/tmp"
                "XDG_CACHE_HOME" "/tmp"}))
      (when (not= (get res :exit-code) 0)
        (array/push errors
          (string "headless nvim verification failed: " (string/trim (get res :stderr)))))))

  {:ok (= (length errors) 0)
   :fnl-count (length fnl-files)
   :rendered-count rendered-count
   :compiled-count compiled-count
   :nvim-headless (truthy? nvim-bin)
   :errors errors})

(defn main
  [& _args]
  (def repo-root (common/find-repo-root))
  (def res (check-repo-nvim repo-root))
  (if (get res :ok)
    (do
      (print (string "[PASS] nvim: verified " (get res :fnl-count) " Fennel/Nix Neovim files"
                     (if (get res :nvim-headless) " (+ headless nvim)." ".")))
      (os/exit 0))
    (do
      (each err (get res :errors)
        (eprint "  [FAIL] " err))
      (eprint (string "[FAIL] nvim: " (length (get res :errors)) " error(s) found."))
      (os/exit 1))))
