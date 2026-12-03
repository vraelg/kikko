#!/usr/bin/env janet
# scripts/check-gomplate.janet
# Real upstream `gomplate` template renderer & verifier across:
#   - `resources/etc/**/*.tmpl`      -> `kikko.host.etcGomplateContext`
#   - `resources/dotfiles/**/*.tmpl` -> `kikko.host.mkDotfilesGomplateContext` (Guest & Host)
#   - `resources/docs/**/*.tmpl`     -> `kikko.host.mkDocsGomplateContext` (Host & Guest)
#
# Uses the real upstream `gomplate` CLI (`--left-delim '<%' --right-delim '%>' --missing-key error`)
# with zero custom template parser, returning rendered text maps so downstream checks
# (`check-docs`, `check-nvim`, `check-helix`, `check-hypr`) validate exact rendered output.

(import ./lib/common)
(import ./lib/json)

(defn- rm-rf
  "Recursively remove a temporary directory under `/tmp`."
  [path]
  (when (and path (string/has-prefix? "/tmp/" path))
    (def st (os/stat path))
    (when st
      (if (= (get st :mode) :directory)
        (do
          (each entry (os/dir path)
            (rm-rf (common/path-join path entry)))
          (try (os/rmdir path) ([_] nil)))
        (try (os/rm path) ([_] nil))))))

(defn- collect-files-map
  "Read all regular files under `root-dir` into a `{rel-path -> content}` table."
  [root-dir]
  (def out @{})
  (defn walk [dir prefix]
    (each entry (sort (os/dir dir))
      (def full (common/path-join dir entry))
      (def rel (if (= prefix "") entry (string prefix "/" entry)))
      (def st (os/lstat full))
      (when st
        (cond
          (= (get st :mode) :directory) (walk full rel)
          (= (get st :mode) :file)      (put out rel (slurp full))))))
  (when (os/stat root-dir)
    (walk root-dir ""))
  out)

(defn render-tree-with-gomplate
  "Render all `*.tmpl` files under `src-dir` with upstream `gomplate` against `ctx`.
Returns `{:ok bool :files {rel -> text} :error str?}`."
  [gomplate-bin src-dir ctx &named exclude-top-dirs]
  (def tag (common/unique-tmp-tag))
  (def tmp-root (string "/tmp/kikko-gomplate-" tag))
  (def ctx-file (string tmp-root "/context.json"))
  (def out-dir (string tmp-root "/out"))
  (os/mkdir tmp-root)
  (os/mkdir out-dir)
  (defer (rm-rf tmp-root)
    (spit ctx-file (json/encode ctx))
    (def argv
      @[gomplate-bin
        "--left-delim" "<%"
        "--right-delim" "%>"
        "--missing-key" "error"
        "--context" (string ".=file://" ctx-file "?type=application/json")
        "--input-dir" src-dir
        "--include" "*.tmpl"
        "--output-map" (string out-dir "/<% .in | strings.TrimSuffix \".tmpl\" %>")])
    (when exclude-top-dirs
      (each d exclude-top-dirs
        (array/push argv "--exclude" (string d "/*"))
        (array/push argv "--exclude" (string d "/**/*"))))
    (def res (common/run-proc argv :cwd "/tmp"))
    (if (= (get res :exit-code) 0)
      {:ok true :files (collect-files-map out-dir)}
      {:ok false
       :files @{}
       :error (string/trim (string (get res :stderr) (get res :stdout)))})))

(defn render-single-with-gomplate
  "Render a single `.tmpl` file with upstream `gomplate` against `ctx`."
  [gomplate-bin tmpl-path ctx]
  (def tag (common/unique-tmp-tag))
  (def tmp-root (string "/tmp/kikko-gomplate-one-" tag))
  (def ctx-file (string tmp-root "/context.json"))
  (os/mkdir tmp-root)
  (defer (rm-rf tmp-root)
    (spit ctx-file (json/encode ctx))
    (def res
      (common/run-proc
        [gomplate-bin
         "--left-delim" "<%"
         "--right-delim" "%>"
         "--missing-key" "error"
         "--context" (string ".=file://" ctx-file "?type=application/json")
         "-f" tmpl-path]
        :cwd "/tmp"))
    (if (= (get res :exit-code) 0)
      {:ok true :text (get res :stdout)}
      {:ok false :error (string/trim (string (get res :stderr) (get res :stdout)))})))

(defn eval-gomplate-contexts
  "Evaluate `gomplateContexts` from `tests/eval.nix` via `nix-instantiate`."
  [repo-root]
  (def store-args (common/nix-store-args))
  (def expr (string "(import " (common/path-join repo-root "tests/eval.nix") " {}).gomplateContexts"))
  (def argv (array/concat @["nix-instantiate"] store-args @["--eval" "--strict" "--json" "-E" expr]))
  (def res (common/run-proc argv :cwd repo-root))
  (when (not= (get res :exit-code) 0)
    (error (string "failed to evaluate tests/eval.nix gomplateContexts:\n" (get res :stderr))))
  (json/decode (get res :stdout)))

(defn check-repo-gomplate
  "Render and verify every `.tmpl` template under `resources/{etc,dotfiles,docs}` using real upstream `gomplate`."
  [repo-root &named contexts]
  (def errors @[])
  (def rendered @{})
  (def gomplate-bin (common/which "gomplate"))
  (when (nil? gomplate-bin)
    (break {:ok false
            :tmpl-count 0
            :rendered rendered
            :errors @["`gomplate` binary not found in PATH (enter `nix develop .#verify` or install `pkgs.gomplate`)"]}))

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

  # Ensure zero stray Wave-5G `.in` or `.nix` template wrappers remain under `resources/{etc,dotfiles,docs}`
  (def stray-wrappers
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (or (string/has-prefix? "resources/etc/" rel)
                 (string/has-prefix? "resources/dotfiles/" rel)
                 (string/has-prefix? "resources/docs/" rel))
             (or (string/has-suffix? ".in" rel)
                 (string/has-suffix? ".nix" rel))))))
  (each rel stray-wrappers
    (array/push errors (string rel ": unexpected `.in`/`.nix` template wrapper (use canonical `.tmpl` for `gomplate`)")))

  (def host-excluded-dotfiles ["ante" "helix" "herdr" "kwt" "nvim"])
  (def guest-excluded-dotfiles ["fnott" "foot" "fuzzel" "hypr" "imv" "satty" "waybar" "wob" "zathura"])

  (def render-jobs
    @[["etc"          "resources/etc"      etc-ctx           nil]
      ["dotfiles"     "resources/dotfiles" dotfiles-ctx      guest-excluded-dotfiles]
      ["docs"         "resources/docs"     docs-ctx          nil]])
  (when dotfiles-host-ctx
    (array/push render-jobs ["dotfilesHost" "resources/dotfiles" dotfiles-host-ctx host-excluded-dotfiles]))
  (when docs-guest-ctx
    (array/push render-jobs ["docsGuest" "resources/docs" docs-guest-ctx nil]))

  (var rendered-count 0)
  (each [label rel-dir ctx excl] render-jobs
    (def src-dir (common/path-join repo-root rel-dir))
    (def r (render-tree-with-gomplate gomplate-bin src-dir ctx :exclude-top-dirs excl))
    (if (not (get r :ok))
      (array/push errors (string label " (" rel-dir "): gomplate render failed:\n" (get r :error)))
      (do
        (def files (get r :files))
        (put rendered label files)
        (+= rendered-count (length files))
        (eachp [rel-out content] files
          (when (truthy? (string/find "<%" content))
            (array/push errors
              (string rel-dir "/" rel-out ".tmpl (" label "): unrendered '<%' delimiter left in output")))))))

  # Render firewall variants (`airgap=true` and `hasLanAppVmUids=true`) with upstream `gomplate`
  (def nft-tmpl (common/path-join repo-root "resources/etc/nftables.conf.tmpl"))
  (when (common/file-exists? nft-tmpl)
    (each [vlabel extra]
          [["airgap" {"airgap" true}]
           ["lanAppVm" {"hasLanAppVmUids" true "lanAppVmUidsCsv" "15001" "lanAppVmUids" @[15001]}]
           ["ipv6Enabled" {"disableIpv6" false}]]
      (def rr (render-single-with-gomplate gomplate-bin nft-tmpl (merge etc-ctx extra)))
      (if (not (get rr :ok))
        (array/push errors (string "resources/etc/nftables.conf.tmpl (" vlabel "): " (get rr :error)))
        (put rendered (string "nft-" vlabel) (get rr :text)))))

  # Render RECOVERY.md.tmpl across Btrfs, Bcachefs, and Thin-LVM variants and assert zero leaked `''${` escapes
  (def recovery-tmpl (common/path-join repo-root "resources/docs/RECOVERY.md.tmpl"))
  (when (common/file-exists? recovery-tmpl)
    (def base-sum (or (get docs-ctx "storageSummary") {}))
    (each [vlabel sum-extra fs-val]
          [["btrfs" {"filesystem" "btrfs" "lvm" false "thinPool" false} "btrfs"]
           ["bcachefs" {"filesystem" "bcachefs" "lvm" false "thinPool" false} "bcachefs"]
           ["lvm-thin" {"filesystem" "xfs" "lvm" true "thinPool" true} "xfs"]]
      (def vctx (merge docs-ctx {"filesystem" fs-val "storageSummary" (merge base-sum sum-extra)}))
      (def rr (render-single-with-gomplate gomplate-bin recovery-tmpl vctx))
      (if (not (get rr :ok))
        (array/push errors (string "resources/docs/RECOVERY.md.tmpl (" vlabel "): " (get rr :error)))
        (when (truthy? (string/find "''${" (get rr :text)))
          (array/push errors
            (string "resources/docs/RECOVERY.md.tmpl (" vlabel "): leaked literal `''${` Nix escape"))))))

  {:ok (= (length errors) 0)
   :tmpl-count (length tmpl-files)
   :rendered-count rendered-count
   :rendered rendered
   :errors errors})

(defn self-test
  []
  (def gomplate-bin (common/which "gomplate"))
  (assert gomplate-bin "gomplate binary must be present in PATH for self-test")
  (def tag (common/unique-tmp-tag))
  (def tmp-dir (string "/tmp/kikko-gomplate-selftest-" tag))
  (os/mkdir tmp-dir)
  (defer (rm-rf tmp-dir)
    (def ok-tmpl (string tmp-dir "/ok.tmpl"))
    (spit ok-tmpl "Port <% .sshPort %>\n<%- if .pam.sshUsePam %>yes<%- else %>no<%- end %>\n<% range .vms %><% .id %>@<% $.hostName %><% end %>")
    (def r1 (render-single-with-gomplate gomplate-bin ok-tmpl
              {"sshPort" 22 "hostName" "kikko" "pam" {"sshUsePam" false} "vms" @[{"id" "sandbox.alpha"}]}))
    (assert (get r1 :ok) (string "expected valid template to pass, got: " (get r1 :error)))
    (assert (= (get r1 :text) "Port 22no\nsandbox.alpha@kikko")
            (string "unexpected render output: " (describe (get r1 :text))))

    (def bad-tmpl (string tmp-dir "/bad.tmpl"))
    (spit bad-tmpl "<% .missingKey %>")
    (def r2 (render-single-with-gomplate gomplate-bin bad-tmpl {"sshPort" 22}))
    (assert (not (get r2 :ok)) "expected missing key to fail closed under --missing-key error"))
  0)

(defn main
  [& args]
  (when (= (get args 1) "--self-test")
    (os/exit (self-test)))
  (def repo-root (common/find-repo-root))
  (def res (check-repo-gomplate repo-root))
  (if (get res :ok)
    (do
      (print (string "[PASS] gomplate: rendered & verified all " (get res :tmpl-count)
                     " .tmpl files (" (get res :rendered-count) " outputs) via upstream `gomplate`."))
      (os/exit 0))
    (do
      (each err (get res :errors)
        (eprint "gomplate error: " err))
      (os/exit 1))))
