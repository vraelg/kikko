#!/usr/bin/env janet
# scripts/verify.janet
# Unified 5-stage verification runner for Kikko (offline / sandbox-safe).
# Runs:
#   1. Janet compile check (`janet -k`) on all `.janet` files + standalone CLI `--self-test`s
#   2. Shell syntax (`bash -n` + `shellcheck`) & zero-crate Rust workspace (`cargo test`, musl check, 9 binary `--self-test`s)
#   3. Nix AST parse (`nix-instantiate --parse`) on all `.nix` files
#   4. RFC 145 `nixdoc` docstring & attachment check (`check-nixdoc.janet`)
#   5. Pure-Nix + mock-module evaluation suite (`tests/eval.nix`), real upstream `gomplate`
#      rendering (`check-gomplate.janet`), Rust JSON manifest validators & doc-sync (`check-docs.janet`)
#      (+ optional `--flake` for real-Nixpkgs `.drvPath` matrix when `flake.lock` is present)
#
# Writes a cryptographic working-tree verification stamp on 100% pass so
# Antigravity's `Stop` and `PreToolUse` hooks can verify reality deterministically.

(import ./lib/common)
(import ./lib/json)
(import ./check-nixdoc :as nixdoc)
(import ./check-docs :as docs)
(import ./check-gomplate :as gomplate-check)
(import ./check-nvim :as nvim-check)
(import ./check-helix :as helix-check)
(import ./check-hypr :as hypr-check)
(import ./gen-api-docs :as api-docs)

(defn- scrub-nix-interpolations
  "Replace balanced Nix `${...}` interpolations inside a Nix `''...''` shell body with safe shell placeholder tokens so `bash -n` can syntax-check inline Nix shell scripts."
  [src]
  (def out @"")
  (def n (length src))
  (var i 0)
  (while (< i n)
    (def b (get src i))
    (cond
      # Nix `''` escape sequences inside indented strings: `'''` -> `''`, `''$` -> `$`
      (and (= b (chr "'")) (< (+ i 2) n) (= (get src (+ i 1)) (chr "'")) (= (get src (+ i 2)) (chr "$")))
      (do (buffer/push-byte out (chr "$")) (+= i 3))

      (and (= b (chr "'")) (< (+ i 2) n) (= (get src (+ i 1)) (chr "'")) (= (get src (+ i 2)) (chr "'")))
      (do (buffer/push-string out "''") (+= i 3))

      # Nix `${...}` interpolation -> safe placeholder
      (and (= b (chr "$")) (< (+ i 1) n) (= (get src (+ i 1)) (chr "{"))
           (or (= i 0) (not= (get src (- i 1)) (chr "\\"))))
      (do
        (var depth 1)
        (var j (+ i 2))
        (var in-dq false)
        (while (and (< j n) (> depth 0))
          (def c (get src j))
          (cond
            in-dq
            (cond
              (and (= c (chr "\\")) (< (+ j 1) n)) (++ j)
              (= c (chr "\"")) (set in-dq false))
            (= c (chr "\"")) (set in-dq true)
            (= c (chr "{")) (++ depth)
            (= c (chr "}")) (-- depth))
          (++ j))
        # Preserve line count inside multi-line `${...}` expressions
        (def expr-slice (string/slice src i j))
        (def has-nl? (truthy? (string/find "\n" expr-slice)))
        (if has-nl?
          (buffer/push-string out "true")
          (buffer/push-string out "__KIKKO_NIX__"))
        (set i j))

      (do
        (buffer/push-byte out b)
        (++ i))))
  (string out))

(defn- extract-inline-nix-shell-scripts
  "Extract `writeShellScriptBin`, `writeShellScript`, and (when `include-systemd?` is true) `script = '' ... ''` bodies from Nix modules."
  [src &opt include-systemd?]
  (def out @[])
  (def n (length src))
  (defn skip-indented [start-k]
    (var j (+ start-k 2))
    (var end-pos nil)
    (while (< (+ j 1) n)
      (cond
        (and (= (get src j) (chr "$")) (= (get src (+ j 1)) (chr "{"))
             (or (= j 0) (not= (get src (- j 1)) (chr "'"))))
        (do
          (var depth 1)
          (+= j 2)
          (var in-dq false)
          (while (and (< j n) (> depth 0))
            (def c (get src j))
            (cond
              in-dq
              (cond
                (and (= c (chr "\\")) (< (+ j 1) n)) (++ j)
                (= c (chr "\"")) (set in-dq false))
              (= c (chr "\"")) (set in-dq true)
              (= c (chr "{")) (++ depth)
              (= c (chr "}")) (-- depth))
            (++ j)))

        (and (= (get src j) (chr "'")) (= (get src (+ j 1)) (chr "'")))
        (cond
          (and (< (+ j 2) n) (= (get src (+ j 2)) (chr "'"))) (+= j 3)
          (and (< (+ j 2) n) (= (get src (+ j 2)) (chr "$"))) (+= j 3)
          (and (< (+ j 2) n) (= (get src (+ j 2)) (chr "\\"))) (+= j 3)
          (do (set end-pos j) (break)))

        (++ j)))
    end-pos)

  (var pos 0)
  (while (< pos n)
    (def p1 (string/find "writeShellScriptBin \"" src pos))
    (def p2 (string/find "writeShellScript \"" src pos))
    (def p3 (if include-systemd? (string/find "script = ''" src pos) nil))
    (var hit nil)
    (var kind nil)
    (each [p k] [[p1 :wsb] [p2 :ws] [p3 :sys]]
      (when (and p (or (nil? hit) (< p hit)))
        (set hit p)
        (set kind k)))
    (when (nil? hit) (break))
    (if (= kind :sys)
      (do
        (def k (+ hit 9))
        (def end-pos (skip-indented k))
        (if end-pos
          (do
            (array/push out [(string "systemd-script@" hit) (string/slice src (+ k 2) end-pos)])
            (set pos (+ end-pos 2)))
          (set pos (+ k 2))))
      (do
        (def q1 (string/find "\"" src hit))
        (def q2 (and q1 (string/find "\"" src (+ q1 1))))
        (when (nil? q2) (break))
        (def sname (string/slice src (+ q1 1) q2))
        (var k (+ q2 1))
        (while (and (< k n) (let [b (get src k)] (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\n")))))
          (++ k))
        (if (and (< (+ k 1) n) (= (get src k) (chr "'")) (= (get src (+ k 1)) (chr "'"))
                 (or (>= (+ k 2) n) (not= (get src (+ k 2)) (chr "'"))))
          (do
            (def end-pos (skip-indented k))
            (if end-pos
              (do
                (array/push out [sname (string/slice src (+ k 2) end-pos)])
                (set pos (+ end-pos 2)))
              (set pos (+ k 2))))
          (set pos (+ q2 1))))))
  out)

(defn main
  [& args]
  (def t0 (os/clock))
  (def quiet? (truthy? (find |(= $ "--quiet") args)))
  (def no-stamp? (truthy? (find |(= $ "--no-stamp") args)))
  (def run-flake? (truthy? (find |(= $ "--flake") args)))
  (def allow-missing-tools? (= (os/getenv "KIKKO_ALLOW_MISSING_TOOLS") "1"))
  (def repo-root (common/find-repo-root))
  (def failures @[])

  (defn log [msg]
    (when (not quiet?) (print msg)))

  # ---------------------------------------------------------------------------
  # [1/5] Janet compile check (`janet -k`)
  # ---------------------------------------------------------------------------
  (def janet-files
    (common/walk-files repo-root
      (fn [rel _abs] (string/has-suffix? ".janet" rel))))
  (var janet-ok true)
  (each rel janet-files
    (def res (common/run-proc ["janet" "-k" rel] :cwd repo-root))
    (when (not= (get res :exit-code) 0)
      (set janet-ok false)
      (array/push failures
        (string "janet -k " rel ":\n" (string/trim (string (get res :stdout) (get res :stderr)))))))
  (each st-rel ["resources/bin/kikko-theme.janet"
                "resources/bin/kikko-menu.janet"
                "resources/bin/kikko-kernel.janet"
                "resources/bin/kikko-sync-bundle.janet"
                "resources/bin/kikko-hydrate.janet"
                "scripts/check-gomplate.janet"
                "scripts/gen-wl-proto.janet"
                "scripts/kikko-brick.janet"
                "scripts/kikko-plan.janet"
                ".agents/hooks/pre-tool-gate.janet"]
    (when (common/file-exists? (common/path-join repo-root st-rel))
      (def bres (common/run-proc ["janet" st-rel "--self-test"] :cwd repo-root))
      (when (not= (get bres :exit-code) 0)
        (set janet-ok false)
        (array/push failures
          (string "janet " st-rel " --self-test:\n"
                  (string/trim (string (get bres :stdout) (get bres :stderr))))))))
  (if janet-ok
    (log (string "[PASS] [1/5] janet: compiled " (length janet-files) " .janet files & ran standalone CLI --self-test suites cleanly."))
    (eprint "[FAIL] [1/5] janet compile check failed."))

  # ---------------------------------------------------------------------------
  # [2/5] Shell syntax (`bash -n` + `shellcheck`) & zero-crate Rust workspace (`rust/`)
  # ---------------------------------------------------------------------------
  (def sh-files
    (common/walk-files repo-root
      (fn [rel _abs] (string/has-suffix? ".sh" rel))))
  (var sh-ok true)
  (def shellcheck-bin (common/which "shellcheck"))
  (when (and (not shellcheck-bin) (not allow-missing-tools?))
    (set sh-ok false)
    (array/push failures "missing required tool `shellcheck` on PATH (set KIKKO_ALLOW_MISSING_TOOLS=1 only for degraded offline sandboxes)"))
  (each rel sh-files
    (def res (common/run-proc ["bash" "-n" rel] :cwd repo-root))
    (when (not= (get res :exit-code) 0)
      (set sh-ok false)
      (array/push failures
        (string "bash -n " rel ":\n" (string/trim (get res :stderr)))))
    (when shellcheck-bin
      (def sc-res (common/run-proc [shellcheck-bin "-S" "error" rel] :cwd repo-root))
      (when (not= (get sc-res :exit-code) 0)
        (set sh-ok false)
        (array/push failures
          (string "shellcheck " rel ":\n" (string/trim (get sc-res :stdout)))))))

  # Extract & syntax-check inline Nix `writeShellScriptBin` / `writeShellScript` blocks
  # (and systemd `script = ''...''` + `shellcheck -s bash -S warning` on EVERY `bricks/*.nix`).
  (var inline-sh-count 0)
  (var brick-sc-count 0)
  (def all-brick-nix
    (common/walk-files repo-root
      (fn [rel _abs]
        (and (string/has-prefix? "bricks/" rel)
             (string/has-suffix? ".nix" rel)
             (not (string/has-prefix? "bricks/disko/" rel))
             (not= rel "bricks/default.nix")
             (not= rel "bricks/appliances.nix")))))
  (def inline-shell-targets
    (array/concat @["modules/cli/desktop.nix" "modules/cli/admin.nix" "modules/cli/vm-runtime.nix"
                    "modules/cli/vm-tools.nix" "modules/host/vms.nix" "modules/host/desktop.nix"
                    "modules/microvm/default.nix" "modules/guest/brokers.nix"]
                  all-brick-nix))
  (each nix-rel inline-shell-targets
    (def abs (common/path-join repo-root nix-rel))
    (def is-brick? (string/has-prefix? "bricks/" nix-rel))
    (when (common/file-exists? abs)
      (each [sname body] (extract-inline-nix-shell-scripts (slurp abs) is-brick?)
        (++ inline-sh-count)
        (def scrubbed (scrub-nix-interpolations body))
        (def bres (common/run-proc ["bash" "-n"] :stdin-str scrubbed :cwd repo-root))
        (when (not= (get bres :exit-code) 0)
          (set sh-ok false)
          (array/push failures
            (string "inline shell `bash -n` failed for " nix-rel " (" sname "):\n"
                    (string/trim (get bres :stderr)))))
        (when (and is-brick? shellcheck-bin)
          (++ brick-sc-count)
          # Exclude SC2154 (Nix-interpolated helper vars like detectWaylandEnv) while enforcing
          # quoting, SC2155, trap, glob, and redirect warnings on every brick inline script.
          (def sc-res (common/run-proc [shellcheck-bin "-s" "bash" "-S" "warning" "-e" "SC2154" "-"] :stdin-str scrubbed :cwd repo-root))
          (when (not= (get sc-res :exit-code) 0)
            (set sh-ok false)
            (array/push failures
              (string "inline brick `shellcheck` failed for " nix-rel " (" sname "):\n"
                      (string/trim (string (get sc-res :stdout) (get sc-res :stderr))))))))))

  # Enforce complete retirement of legacy C sources (`resources/c/`)
  (def stray-c-files
    (common/walk-files repo-root
      (fn [rel _abs] (or (string/has-suffix? ".c" rel) (string/has-suffix? ".h" rel)))))
  (when (> (length stray-c-files) 0)
    (set sh-ok false)
    (array/push failures
      (string "unexpected legacy C source(s) found (all boundary/CLI helpers are pure Rust under rust/): "
              (string/join stray-c-files ", "))))

  (def tmp-noexec?
    (if (common/file-exists? "/proc/mounts")
      (truthy?
        (find (fn [ln]
                (def cols (string/split " " (string/trim ln)))
                (and (>= (length cols) 4)
                     (= (get cols 1) "/tmp")
                     (truthy? (find |(= $ "noexec") (string/split "," (get cols 3))))))
              (string/split "\n" (slurp "/proc/mounts"))))
      false))
  (defn- mk-exec-cache-dir
    [suffix]
    (if-let [custom-dir (os/getenv "KIKKO_VERIFY_CACHE_DIR")]
      (do
        (when (not (common/dir-exists? custom-dir)) (try (os/mkdir custom-dir) ([_] nil)))
        (common/path-join custom-dir suffix))
      (if (and tmp-noexec? (or (os/getenv "XDG_CACHE_HOME") (os/getenv "HOME")))
        (let [base (or (os/getenv "XDG_CACHE_HOME") (string (os/getenv "HOME") "/.cache"))]
          (when (not (common/dir-exists? base)) (try (os/mkdir base) ([_] nil)))
          (string base "/kikko-verify-" suffix "-" (common/current-uid-tag)))
        (string "/tmp/kikko-verify-" suffix "-" (common/current-uid-tag)))))

  # Zero-crate Rust workspace (`rust/`): `cargo test --offline --locked`, musl check & all 9 binary `--self-test`s
  (var rust-built-count 0)
  (var rust-musl-checked? false)
  (var rust-guest-ipc-bin nil)
  (var rust-sys-cli-bin nil)
  (var rust-vm-cli-bin nil)
  (when (common/file-exists? (common/path-join repo-root "rust/Cargo.toml"))
    (defn find-rust-tool [tool]
      (or (common/which tool)
          (when-let [d (os/getenv "KIKKO_RUST_BIN_DIR")]
            (let [cand (common/path-join d tool)]
              (when (common/file-exists? cand) cand)))))

    (def host-arch (string/trim (get (common/run-proc ["uname" "-m"]) :stdout)))
    (def musl-target (string host-arch "-unknown-linux-musl"))
    (def cargo-bin (find-rust-tool "cargo"))
    (def rustc-bin (find-rust-tool "rustc"))
    (if (not (and cargo-bin rustc-bin))
      (if allow-missing-tools?
        (log "[WARN] [2/5] Rust toolchain (`cargo`/`rustc`) missing; skipping Rust workspace checks (KIKKO_ALLOW_MISSING_TOOLS=1).")
        (do
          (set sh-ok false)
          (array/push failures "missing required Rust toolchain (`cargo` + `rustc`) on PATH (or KIKKO_RUST_BIN_DIR); enter `nix develop .#verify` or set KIKKO_ALLOW_MISSING_TOOLS=1")))
      (do
        (def rust-target-dir (mk-exec-cache-dir "rust"))
        (def cargo-vendor-dir
          (or (os/getenv "KIKKO_CARGO_VENDOR_DIR")
              (let [v-res (common/run-proc ["nix" "--extra-experimental-features" "nix-command flakes"
                                            "build" "--no-link" "--print-out-paths" "--offline"
                                            ".#kikko-cargo-vendor"]
                                           :cwd repo-root)]
                (when (= (get v-res :exit-code) 0)
                  (let [p (string/trim (get v-res :stdout))]
                    (when (and (> (length p) 0) (common/dir-exists? p)) p))))))
        (def cargo-vendor-args
          (if cargo-vendor-dir
            @["--config" "source.crates-io.replace-with=\"vendored-sources\""
              "--config" (string "source.vendored-sources.directory=\"" cargo-vendor-dir "\"")]
            @[]))
        (def rust-env
          (merge (os/environ)
                 {"RUSTC" rustc-bin
                  "CARGO_TARGET_DIR" rust-target-dir
                  "RUSTFLAGS" "-D warnings"
                  "PATH" (string (common/parent-dir rustc-bin) ":" (or (os/getenv "PATH") ""))}))
        (def rtest
          (common/run-proc
            (array/concat @[cargo-bin "test" "--offline" "--locked"] cargo-vendor-args @["--manifest-path" "rust/Cargo.toml" "--workspace"])
            :cwd repo-root :env rust-env))
        (when (not= (get rtest :exit-code) 0)
          (set sh-ok false)
          (array/push failures
            (string "cargo test --offline --locked:\n"
                    (string/trim (string (get rtest :stdout) (get rtest :stderr))))))
        # Also type-check the musl target (`#[cfg(target_env = "musl")]` paths) whenever musl rust-std is installed
        (def sysroot (string/trim (get (common/run-proc [rustc-bin "--print" "sysroot"] :env rust-env) :stdout)))
        (when (and (not= sysroot "") (common/dir-exists? (string sysroot "/lib/rustlib/" musl-target)))
          (def mchk
            (common/run-proc
              (array/concat @[cargo-bin "check" "--offline" "--locked"] cargo-vendor-args @["--manifest-path" "rust/Cargo.toml" "--workspace" "--target" musl-target])
              :cwd repo-root :env rust-env))
          (if (= (get mchk :exit-code) 0)
            (set rust-musl-checked? true)
            (do
              (set sh-ok false)
              (array/push failures
                (string "cargo check --target " musl-target ":\n"
                        (string/trim (string (get mchk :stdout) (get mchk :stderr))))))))
        (def rbuild
          (common/run-proc
            (array/concat @[cargo-bin "build" "--offline" "--locked"] cargo-vendor-args @["--manifest-path" "rust/Cargo.toml" "--workspace" "--bins"])
            :cwd repo-root :env rust-env))
        (if (not= (get rbuild :exit-code) 0)
          (do
            (set sh-ok false)
            (array/push failures
              (string "cargo build --offline --locked:\n"
                      (string/trim (string (get rbuild :stdout) (get rbuild :stderr))))))
          (do
            (def rust-bins
              ["kikko-wayland-relay" "kikko-serial-hub" "kikko-vsock-gate"
               "kikko-fido2-guest" "kikko-mcast-join" "kikko-fido2-broker"
               "kikko-guest-ipc" "kikko-sys-cli" "kikko-vm-cli"])
            (each name rust-bins
              (def bpath (common/path-join rust-target-dir "debug" name))
              (if (not (common/file-exists? bpath))
                (do
                  (set sh-ok false)
                  (array/push failures (string "expected built Rust binary missing: " bpath)))
                (do
                  (++ rust-built-count)
                  (case name
                    "kikko-guest-ipc" (set rust-guest-ipc-bin bpath)
                    "kikko-sys-cli"   (set rust-sys-cli-bin bpath)
                    "kikko-vm-cli"    (set rust-vm-cli-bin bpath))
                  (def st-args
                    (cond
                      (= name "kikko-fido2-broker") [bpath "--self-test" "--require-sys"]
                      (or (= name "kikko-guest-ipc") (= name "kikko-sys-cli") (= name "kikko-vm-cli"))
                      [bpath "--self-test-all"]
                      [bpath "--self-test"]))
                  (def tres (common/run-proc st-args :cwd repo-root))
                  (when (not= (get tres :exit-code) 0)
                    (set sh-ok false)
                    (array/push failures
                      (string name " self-test:\n" (string/trim (string (get tres :stdout) (get tres :stderr))))))
                  (when (= name "kikko-fido2-broker")
                    (def rd-pos (common/path-join rust-target-dir "fido-rd.bin"))
                    (def rd-neg (common/path-join rust-target-dir "kbd-rd.bin"))
                    (spit rd-pos "\x06\xd0\xf1\x09\x01\xa1\x01")
                    (spit rd-neg "\x05\x01\x09\x06\xa1\x01")
                    (when (or (not= (get (common/run-proc [bpath "--match-hidraw-rd" rd-pos]) :exit-code) 0)
                              (= (get (common/run-proc [bpath "--match-hidraw-rd" rd-neg]) :exit-code) 0))
                      (set sh-ok false)
                      (array/push failures "kikko-fido2-broker --match-hidraw-rd positive/negative check failed")))))))))))

  (if sh-ok
    (log (string "[PASS] [2/5] shell & rust: checked " (length sh-files) " .sh + " inline-sh-count " inline Nix shell script(s)"
                 (if shellcheck-bin (string " (bash -n + " brick-sc-count " brick shellcheck)") " (bash -n)")
                 (if (> rust-built-count 0)
                   (string " + " rust-built-count " Rust binaries (-D warnings + cargo test"
                           (if rust-musl-checked? " + musl check" "")
                           " + --self-test).")
                   ".")))
    (eprint "[FAIL] [2/5] shell & rust check failed."))

  # ---------------------------------------------------------------------------
  # [3/5] Nix AST syntax check (`nix-instantiate --parse`)
  # ---------------------------------------------------------------------------
  (def nix-files
    (common/walk-files repo-root
      (fn [rel _abs] (string/has-suffix? ".nix" rel))))
  (def store-args (common/nix-store-args))
  (def parse-argv (array/concat @["nix-instantiate"] store-args @["--parse"] nix-files))
  (def parse-res (common/run-proc parse-argv :cwd repo-root))
  (if (= (get parse-res :exit-code) 0)
    (log (string "[PASS] [3/5] nix-parse: parsed all " (length nix-files) " .nix files cleanly."))
    (do
      (array/push failures
        (string "nix-instantiate --parse:\n" (string/trim (get parse-res :stderr))))
      (eprint "[FAIL] [3/5] nix-instantiate --parse failed.")))

  # ---------------------------------------------------------------------------
  # [4/5] RFC 145 `nixdoc` docstring & offline API doc generation check
  # ---------------------------------------------------------------------------
  (def nixdoc-res (nixdoc/check-repo-nixdoc repo-root nix-files))
  (def api-tmp-dir (string "/tmp/kikko-verify-api-" (common/current-uid-tag)))
  (def api-res (api-docs/generate-api-docs repo-root api-tmp-dir))
  (when (< (get api-res :total-docs 0) 250)
    (array/push failures
      (string "gen-api-docs: expected >= 250 RFC 145 docstrings, got " (get api-res :total-docs 0))))
  (if (and (get nixdoc-res :ok) (>= (get api-res :total-docs 0) 250))
    (log (string "[PASS] [4/5] nixdoc: verified " (get nixdoc-res :doc-count)
                 " RFC 145 docstrings across " (get nixdoc-res :file-count)
                 " .nix files & compiled offline API docs."))
    (do
      (each err (get nixdoc-res :errors)
        (array/push failures (string "nixdoc: " err)))
      (eprint "[FAIL] [4/5] nixdoc check failed.")))

  # ---------------------------------------------------------------------------
  # [5/5] Pure-Nix & mock-module evaluation (`tests/eval.nix`) + gomplate + doc-sync
  # ---------------------------------------------------------------------------
  (def eval-expr (string "import " (common/path-join repo-root "tests/eval.nix") " {}"))
  (def eval-argv
    (array/concat @["nix-instantiate"] store-args @["--eval" "--strict" "--json" "-E" eval-expr]))
  (def eval-res (common/run-proc eval-argv :cwd repo-root))
  (var eval-passed-count 0)
  (var eval-ok false)
  (var eval-gomplate-ctxs nil)
  (if (not= (get eval-res :exit-code) 0)
    (array/push failures
      (string "tests/eval.nix evaluation error:\n" (string/trim (get eval-res :stderr))))
    (do
      (def parsed (json/decode (get eval-res :stdout)))
      (set eval-passed-count (get parsed "passed" 0))
      (set eval-gomplate-ctxs (get parsed "gomplateContexts"))
      (if (get parsed "ok")
        (do
          (set eval-ok true)
          (when-let [json-map (get parsed "jsonPayloads")]
            (defn validate-json-manifest [jkey req-keys rust-bin rust-flag]
              (when-let [raw-json (get json-map jkey)]
                (try
                  (let [obj (json/decode raw-json)]
                    (when (not (or (struct? obj) (table? obj)))
                      (error "root is not a JSON object"))
                    (each rk req-keys
                      (when (nil? (get obj rk))
                        (error (string "missing required key \"" rk "\"")))))
                  ([jerr]
                    (set eval-ok false)
                    (array/push failures (string "tests/eval.nix jsonPayloads." jkey " failed JSON decode: " jerr))))
                (when rust-bin
                  (def tmp-json (string "/tmp/kikko-verify-" jkey "-" (common/unique-tmp-tag) ".json"))
                  (defer (try (os/rm tmp-json) ([_] nil))
                    (spit tmp-json raw-json)
                    (def vres (common/run-proc [rust-bin rust-flag tmp-json] :cwd repo-root))
                    (when (not= (get vres :exit-code) 0)
                      (set eval-ok false)
                      (array/push failures
                        (string "Rust " rust-bin " " rust-flag " rejected generated " jkey " JSON:\n"
                                (string/trim (string (get vres :stdout) (get vres :stderr))))))))))
            (validate-json-manifest "ctl"
              ["schemaVersion" "hostName" "privCmd" "sshPort" "nftFamily" "storage" "bins"]
              rust-sys-cli-bin "--validate-ctl")
            (validate-json-manifest "vmRuntime"
              ["schemaVersion" "devUser" "vmBaseStateDir" "bins"]
              rust-vm-cli-bin "--validate-runtime-json")
            (validate-json-manifest "vmManifest"
              ["schemaVersion" "kind" "id" "profileKey" "guestCid" "storeBackend" "toplevel" "kernel" "initrd"]
              rust-vm-cli-bin "--validate-vm-json")
            (validate-json-manifest "appVmManifest"
              ["schemaVersion" "kind" "appKey" "profileKey" "hypervisor" "guestCid" "storeBackend" "toplevel" "kernel" "initrd"]
              rust-vm-cli-bin "--validate-app-json")
            (validate-json-manifest "guestBroker"
              ["schemaVersion" "devUser" "brokerVsockPort" "defaultClipPort" "defaultVsockPort" "bins"]
              rust-guest-ipc-bin "--validate-json")))
        (each f (get parsed "failed" @[])
          (array/push failures
            (string "tests/eval.nix [" (get f "name") "]: expected "
                    (json/encode (get f "expected")) ", got "
                    (json/encode (get f "result"))))))))

  (def gomplate-res
    (if eval-gomplate-ctxs
      (gomplate-check/check-repo-gomplate repo-root :contexts eval-gomplate-ctxs)
      {:ok false :tmpl-count 0 :rendered-count 0 :rendered @{}
       :errors @["tests/eval.nix did not export gomplateContexts"]}))
  (when (not (get gomplate-res :ok))
    (each err (get gomplate-res :errors)
      (array/push failures (string "gomplate: " err))))

  (def gomplate-rendered (get gomplate-res :rendered))
  (def rendered-docs (and gomplate-rendered (get gomplate-rendered "docs")))
  (def rendered-dotfiles (and gomplate-rendered (get gomplate-rendered "dotfiles")))
  (def rendered-dotfiles-host (and gomplate-rendered (get gomplate-rendered "dotfilesHost")))

  (def docs-res (docs/check-repo-docs repo-root :rendered-docs rendered-docs))
  (when (not (get docs-res :ok))
    (each err (get docs-res :errors)
      (array/push failures (string "docs: " err))))

  (def nvim-res (nvim-check/check-repo-nvim repo-root :rendered rendered-dotfiles))
  (when (not (get nvim-res :ok))
    (each err (get nvim-res :errors)
      (array/push failures (string "nvim: " err))))

  (def helix-res (helix-check/check-repo-helix repo-root :rendered rendered-dotfiles))
  (when (not (get helix-res :ok))
    (each err (get helix-res :errors)
      (array/push failures (string "helix: " err))))

  (def hypr-res (hypr-check/check-repo-hypr repo-root :rendered rendered-dotfiles-host))
  (when (not (get hypr-res :ok))
    (each err (get hypr-res :errors)
      (array/push failures (string "hypr: " err))))

  # Optional full Nixpkgs topology, brick, appliance & package `.drvPath` matrix when `--flake` is requested
  # Evaluated in bounded batches so a single `nix eval` process never thrashes Boehm GC across 69+ NixOS closures.
  (when (and run-flake? (common/file-exists? (common/path-join repo-root "flake.lock")))
    (def offline-args
      (if (or (> (length store-args) 0) (truthy? (os/getenv "KIKKO_OFFLINE")))
        @["--offline"]
        @[]))
    (def expected-drv-keys
      ["btrfsGrub" "bcachefsGrub" "limineSecBoot" "zfsNative" "xfsThinLvmCryptenroll"
       "detachedHeaderDualDisk" "omniRoboticsAndCrosvmGpu"
       "ext4LvmDoasPamWindowsKvm" "lanAppVms" "airgapCustomCacheAndMapper"
       "minimalHostNoVms" "minimalHostHypervisor"
       "sourceOnlyWorkstation" "sourceOverlayBundle"
       "guestSourceBundle" "fastBootstrapFallback"
       "portableAutoCpuNvidiaOpenBalanced" "kernelMatrixCacheHitParity"
       "kernelHostBalancedBtrfs" "kernelHostBtrfsBundle" "kernelHostBtrfsNoWifi"
       "kernelHostBalancedBcachefs" "kernelHostBcachefsBundle"
       "kernelHostBcachefsNoWifi" "kernelHostXfsLvm"
       "kernelGuestCan" "kernelGuestGpu"
       "kikkoKernelX86" "kikkoKernelAarch64"
       "kikkoSyncBundleX86" "kikkoSyncBundleAarch64"
       "kikkoHydrateX86" "kikkoHydrateAarch64"
       "workstationPhase1" "workstationHostStock" "workstationHostFull"
       "installIso" "installIsoPhase1" "installIsoOffline" "kikkoInstaller" "disko"
       "nvimConfigCheck" "helixConfigCheck"
       "devToolsX86" "verifyToolsX86" "devToolsAarch64" "verifyToolsAarch64"
       "devShellX86" "verifyShellX86" "devShellAarch64" "verifyShellAarch64"
       "clangCfiHost" "ephemeralDispVmAndMachineId" "antigravityAppVmUnfree"
       "pentestHwReHardware" "wave5FUsbGuardIntelMeiAndVirtiofsOptIn"
       "defaultHostPolkitClosureGuard" "polkitEnabledWorkstation"
       "omarchyIwdPolkitFree" "desktopConveniencePreset"
       "unpatchedEscapeHatchHost" "bareTemplateWorkstation"
       "barePlusAllPhase2ABricks" "standaloneDiskoModulesMatrix"
       "standaloneRustStaticTools" "tuiContractJsonExport"
       "brickCatalogJsonExport" "vmGuiWaylandStandaloneBrick"
       "appliancesMaterializedMatrix" "preAuditHardeningMatrix"
       "optionBMatrix"])
    (def all-matrix-keys (array/concat @[] expected-drv-keys @["defaultWorkstationGuard"]))
    (def batch-size 20)
    (def mparsed @{})
    (var batch-failed? false)
    (var idx 0)
    (while (and (< idx (length all-matrix-keys)) (not batch-failed?))
      (def end-idx (min (+ idx batch-size) (length all-matrix-keys)))
      (def slice (array/slice all-matrix-keys idx end-idx))
      (def expr (string "let m = import ./tests/flake-matrix.nix {}; in { inherit (m) "
                        (string/join slice " ") "; }"))
      (def matrix-res
        (common/run-proc
          (array/concat @["nix" "--extra-experimental-features" "nix-command flakes"]
                        store-args
                        offline-args
                        @["eval" "--impure" "--json" "--expr" expr])
          :cwd repo-root))
      (if (not= (get matrix-res :exit-code) 0)
        (do
          (set batch-failed? true)
          (array/push failures
            (string "tests/flake-matrix.nix:\n" (string/trim (get matrix-res :stderr)))))
        (eachp [k v] (json/decode (get matrix-res :stdout))
          (put mparsed k v)))
      (set idx end-idx))
    (when (not batch-failed?)
      (var matrix-ok true)
      (each k expected-drv-keys
        (def v (get mparsed k))
        (when (not (and (string? v)
                        (string/has-prefix? "/nix/store/" v)
                        (string/has-suffix? ".drv" v)))
          (set matrix-ok false)
          (array/push failures
            (string "tests/flake-matrix.nix [" k "]: expected /nix/store/*.drv, got " (describe v)))))
      (def guard-v (get mparsed "defaultWorkstationGuard"))
      (when (not (and (string? guard-v) (> (length guard-v) 0)))
        (set matrix-ok false)
        (array/push failures
          (string "tests/flake-matrix.nix [defaultWorkstationGuard]: unexpected " (describe guard-v))))
      (when matrix-ok
        (log (string "[PASS] [flake] tests/flake-matrix.nix verified "
                     (length expected-drv-keys) " real-Nixpkgs .drvPath closures + workstation guard."))))
    (def plan-eval-res (common/run-proc ["janet" (common/path-join repo-root "scripts/kikko-plan.janet") "--eval-test"] :cwd repo-root))
    (if (= (get plan-eval-res :exit-code) 0)
      (log (string/trim (get plan-eval-res :stdout)))
      (array/push failures
        (string "kikko-plan.janet --eval-test:\n" (string/trim (get plan-eval-res :stderr))))))

  (if (and eval-ok (get gomplate-res :ok) (get docs-res :ok) (get nvim-res :ok) (get helix-res :ok) (get hypr-res :ok))
    (log (string "[PASS] [5/5] eval, gomplate, docs, nvim, helix & hypr: " eval-passed-count "/" eval-passed-count
                 " Nix assertions + " (get gomplate-res :tmpl-count) " gomplate .tmpl ("
                 (get gomplate-res :rendered-count) " outputs) + "
                 (get docs-res :md-count) " Markdown docs + "
                 (get nvim-res :fnl-count) " Neovim Fennel + "
                 (get helix-res :file-count) " Helix/Steel + "
                 (get hypr-res :theme-count) " themes verified."))
    (eprint "[FAIL] [5/5] eval, gomplate, docs, nvim, helix & hypr check failed."))

  # ---------------------------------------------------------------------------
  # Final verdict & verification stamp
  # ---------------------------------------------------------------------------
  (def elapsed-ms (math/round (* (- (os/clock) t0) 1000)))
  (if (= (length failures) 0)
    (do
      (def wt (common/worktree-state repo-root))
      (when (not no-stamp?)
        (common/write-verify-stamp repo-root wt))
      (log (string "==> [OK] All Kikko verification gates passed in " elapsed-ms
                   " ms (digest " (string/slice (get wt :digest) 0 12) ")."))
      (os/exit 0))
    (do
      (eprint "\nVerification failures:")
      (each f failures
        (eprint "  - " f))
      (eprint (string "\n==> [FAIL] " (length failures) " verification check(s) failed (" elapsed-ms " ms)."))
      (os/exit 1))))
