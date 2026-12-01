#!/usr/bin/env janet
# scripts/verify.janet
# Unified fast verification runner for Kikko (< 300 ms offline / sandboxed).
# Runs:
#   1. Janet compile check (`janet -k`) on all `.janet` files + `kikko-fido2-broker.janet --self-test`
#   2. Shell syntax (`bash -n` + optional `shellcheck`) & static-IPC C/Janet (`-Werror` + `--self-test` when `cc` exists)
#   3. Nix AST parse (`nix-instantiate --parse`) on all `.nix` files
#   4. RFC 145 `nixdoc` docstring & attachment check (`check-nixdoc.janet`)
#   5. Pure-Nix + mock-module evaluation suite (`tests/eval.nix`) & doc-sync (`check-docs.janet`)
#      (+ optional `--flake` for `nix flake check --no-build` when `flake.lock` is present)
#
# Writes a cryptographic working-tree verification stamp on 100% pass so
# Antigravity's `Stop` and `PreToolUse` hooks can verify reality deterministically.

(import ./lib/common)
(import ./lib/json)
(import ./check-nixdoc :as nixdoc)
(import ./check-docs :as docs)
(import ./check-nvim :as nvim-check)
(import ./check-helix :as helix-check)
(import ./check-hypr :as hypr-check)
(import ./check-gomplate :as gomplate-check)
(import ./gen-api-docs :as api-docs)

(defn main
  [& args]
  (def t0 (os/clock))
  (def quiet? (truthy? (find |(= $ "--quiet") args)))
  (def no-stamp? (truthy? (find |(= $ "--no-stamp") args)))
  (def run-flake? (truthy? (find |(= $ "--flake") args)))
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
  (def broker-janet-rel "resources/bin/kikko-fido2-broker.janet")
  (def cli-embedded-janet-rels
    ["scripts/lib/json.janet"
     "resources/bin/kikko-ctl.janet"
     "resources/bin/kikko-doctor.janet"
     "resources/bin/zellij-send-keys.janet"])
  (def vm-embedded-janet-rels
    ["resources/bin/kikko-vm-launch.janet"
     "resources/bin/kikko-vm-tools.janet"
     "resources/bin/kikko-vsock-cli.janet"])
  (def guest-ipc-janet-rel "resources/bin/kikko-guest-ipc.janet")
  (each st-rel [broker-janet-rel
                "resources/bin/kikko-ctl.janet"
                "resources/bin/kikko-doctor.janet"
                "resources/bin/zellij-send-keys.janet"
                "resources/bin/kikko-vm-launch.janet"
                "resources/bin/kikko-vm-tools.janet"
                "resources/bin/kikko-vsock-cli.janet"
                "resources/bin/kikko-guest-ipc.janet"
                "resources/bin/kikko-theme.janet"
                "resources/bin/kikko-menu.janet"
                "resources/bin/kikko-kernel.janet"
                "resources/bin/kikko-sync-bundle.janet"
                "resources/bin/kikko-hydrate.janet"
                "scripts/check-gomplate.janet"]
    (when (common/file-exists? (common/path-join repo-root st-rel))
      (def bres (common/run-proc ["janet" st-rel "--self-test"] :cwd repo-root))
      (when (not= (get bres :exit-code) 0)
        (set janet-ok false)
        (array/push failures
          (string "janet " st-rel " --self-test:\n"
                  (string/trim (string (get bres :stdout) (get bres :stderr))))))))
  (if janet-ok
    (log (string "[PASS] [1/5] janet: compiled " (length janet-files) " .janet files & ran CLI/broker --self-test suites cleanly."))
    (eprint "[FAIL] [1/5] janet compile check failed."))

  # ---------------------------------------------------------------------------
  # [2/5] Shell syntax (`bash -n` + `shellcheck`) & C IPC helpers (`-Werror` + `--self-test`)
  # ---------------------------------------------------------------------------
  (def sh-files
    (common/walk-files repo-root
      (fn [rel _abs] (string/has-suffix? ".sh" rel))))
  (var sh-ok true)
  (def shellcheck-bin (common/which "shellcheck"))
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

  (def c-files
    (common/walk-files repo-root
      (fn [rel _abs] (string/has-suffix? ".c" rel))))
  (def h-files
    (common/walk-files repo-root
      (fn [rel _abs] (string/has-suffix? ".h" rel))))
  (def cc-bin (or (common/which "cc") (common/which "gcc") (common/which "clang")))
  (var c-built-count 0)
  (when (and cc-bin (> (length c-files) 0))
    (def janet-prefix
      (when-let [jb (common/which "janet")]
        (common/parent-dir (common/parent-dir (os/realpath jb)))))
    (def janet-inc
      (cond
        (and janet-prefix (common/file-exists? (string janet-prefix "/include/janet/janet.h")))
        (string janet-prefix "/include/janet")
        (and janet-prefix (common/file-exists? (string janet-prefix "/include/janet.h")))
        (string janet-prefix "/include")
        (common/file-exists? "/usr/include/janet.h") "/usr/include"
        (common/file-exists? "/usr/include/janet/janet.h") "/usr/include/janet"
        nil))
    (def janet-lib
      (cond
        (and janet-prefix (common/file-exists? (string janet-prefix "/lib/libjanet.a")))
        (string janet-prefix "/lib/libjanet.a")
        (common/file-exists? "/usr/lib/libjanet.a") "/usr/lib/libjanet.a"
        (common/file-exists? "/usr/lib64/libjanet.a") "/usr/lib64/libjanet.a"
        nil))
    (def c-hash-buf @"")
    (buffer/push-string c-hash-buf "CC:" cc-bin "\nJINC:" (or janet-inc "") "\nJLIB:" (or janet-lib "") "\n")
    (each rel c-files
      (buffer/push-string c-hash-buf "FILE:" rel "\n" (slurp (common/path-join repo-root rel)) "\n"))
    (each rel h-files
      (buffer/push-string c-hash-buf "HDR:" rel "\n" (slurp (common/path-join repo-root rel)) "\n"))
    (when (common/file-exists? (common/path-join repo-root broker-janet-rel))
      (buffer/push-string c-hash-buf "BROKER:" (slurp (common/path-join repo-root broker-janet-rel)) "\n"))
    (each rel cli-embedded-janet-rels
      (when (common/file-exists? (common/path-join repo-root rel))
        (buffer/push-string c-hash-buf "CLI_JANET:" rel "\n" (slurp (common/path-join repo-root rel)) "\n")))
    (each rel vm-embedded-janet-rels
      (when (common/file-exists? (common/path-join repo-root rel))
        (buffer/push-string c-hash-buf "VM_JANET:" rel "\n" (slurp (common/path-join repo-root rel)) "\n")))
    (when (common/file-exists? (common/path-join repo-root guest-ipc-janet-rel))
      (buffer/push-string c-hash-buf "GUEST_IPC:" (slurp (common/path-join repo-root guest-ipc-janet-rel)) "\n"))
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
    (def c-cache-root
      (if-let [custom-dir (os/getenv "KIKKO_VERIFY_CACHE_DIR")]
        custom-dir
        (if (and tmp-noexec? (or (os/getenv "XDG_CACHE_HOME") (os/getenv "HOME")))
          (let [base (or (os/getenv "XDG_CACHE_HOME") (string (os/getenv "HOME") "/.cache"))]
            (when (not (common/dir-exists? base)) (try (os/mkdir base) ([_] nil)))
            (string base "/kikko-verify-c-" (common/current-uid-tag)))
          (string "/tmp/kikko-verify-c-" (common/current-uid-tag)))))
    (when (not (common/dir-exists? c-cache-root))
      (os/mkdir c-cache-root))
    (def c-cache-hash (common/fnv1a-hex (string c-hash-buf)))
    (def c-cache-dir (common/path-join c-cache-root c-cache-hash))
    (when (not (common/dir-exists? c-cache-dir))
      (os/mkdir c-cache-dir))
    # Prune stale hashed cache subdirectories under `c-cache-root` so `/tmp` does not accumulate old builds
    (try
      (each ent (os/dir c-cache-root)
        (when (not= ent c-cache-hash)
          (def old-dir (common/path-join c-cache-root ent))
          (when (common/dir-exists? old-dir)
            (try
              (each sub (os/dir old-dir)
                (try (os/rm (common/path-join old-dir sub)) ([_] nil)))
              ([_] nil))
            (try (os/rmdir old-dir) ([_] nil)))))
      ([_] nil))

    (def pure-c-targets
      ["kikko-wayland-relay" "kikko-serial-hub" "kikko-vsock-gate" "kikko-fido2-guest" "kikko-mcast-join"])
    (def known-c-rels
      @{"resources/c/kikko-fido2-broker-main.c" true
        "resources/c/kikko-sys-cli-main.c" true
        "resources/c/kikko-vm-cli-main.c" true})
    (each name pure-c-targets
      (put known-c-rels (string "resources/c/" name ".c") true))
    (each rel c-files
      (when (not (get known-c-rels rel))
        (set sh-ok false)
        (array/push failures
          (string "unregistered C source `" rel "` (add to verify.janet C build & --self-test matrix)"))))
    (def atomic-tag (common/unique-tmp-tag))
    (each name pure-c-targets
      (def src-rel (string "resources/c/" name ".c"))
      (def bin-path (common/path-join c-cache-dir name))
      (when (common/file-exists? (common/path-join repo-root src-rel))
        (when (not (common/file-exists? bin-path))
          (def tmp-bin (string bin-path ".tmp-" atomic-tag))
          (def cres
            (common/run-proc
              [cc-bin "-std=c11" "-O2" "-Wall" "-Wextra" "-Werror" "-pedantic" src-rel "-o" tmp-bin]
              :cwd repo-root))
          (if (= (get cres :exit-code) 0)
            (os/rename tmp-bin bin-path)
            (do
              (try (os/rm tmp-bin) ([_] nil))
              (set sh-ok false)
              (array/push failures
                (string cc-bin " " src-rel ":\n" (string/trim (get cres :stderr)))))))
        (when (common/file-exists? bin-path)
          (++ c-built-count)
          (def tres (common/run-proc [bin-path "--self-test"] :cwd repo-root))
          (when (not= (get tres :exit-code) 0)
            (set sh-ok false)
            (array/push failures
              (string name " --self-test:\n" (string/trim (string (get tres :stdout) (get tres :stderr)))))))))

    (when (not (and janet-inc janet-lib))
      (log (string "[WARN] [2/5] skipping embedded Janet+C tests (`kikko-fido2-broker`, `kikko-sys-cli`): "
                   (if (not janet-inc) "janet.h not found" "")
                   (if (and (not janet-inc) (not janet-lib)) " and " "")
                   (if (not janet-lib) "libjanet.a not found" ""))))

    (def broker-main-rel "resources/c/kikko-fido2-broker-main.c")
    (when (and janet-inc janet-lib
               (common/file-exists? (common/path-join repo-root broker-main-rel))
               (common/file-exists? (common/path-join repo-root broker-janet-rel)))
      (def broker-bin (common/path-join c-cache-dir "kikko-fido2-broker"))
      (when (not (common/file-exists? broker-bin))
        (def hdr-path (common/path-join c-cache-dir "kikko-fido2-broker-src.h"))
        (def jsrc (slurp (common/path-join repo-root broker-janet-rel)))
        (def hbuf @"static const unsigned char kikko_fido2_broker_janet_src[] = {")
        (for i 0 (length jsrc)
          (when (= (% i 16) 0) (buffer/push-string hbuf "\n  "))
          (buffer/push-string hbuf (string/format "0x%02x, " (get jsrc i))))
        (buffer/push-string hbuf "0x00\n};\n")
        (spit hdr-path hbuf)
        (def tmp-bin (string broker-bin ".tmp-" atomic-tag))
        (def bres
          (common/run-proc
            [cc-bin "-std=c11" "-O2" "-Wall" "-Wextra" "-Werror"
             (string "-I" c-cache-dir) (string "-I" janet-inc)
             broker-main-rel janet-lib "-lm" "-lpthread" "-ldl" "-o" tmp-bin]
            :cwd repo-root))
        (if (= (get bres :exit-code) 0)
          (os/rename tmp-bin broker-bin)
          (do
            (try (os/rm tmp-bin) ([_] nil))
            (set sh-ok false)
            (array/push failures
              (string cc-bin " " broker-main-rel ":\n" (string/trim (get bres :stderr)))))))
      (when (common/file-exists? broker-bin)
        (++ c-built-count)
        (def btres (common/run-proc [broker-bin "--self-test" "--require-sys"] :cwd repo-root))
        (when (not= (get btres :exit-code) 0)
          (set sh-ok false)
          (array/push failures
            (string "kikko-fido2-broker --self-test --require-sys:\n"
                    (string/trim (string (get btres :stdout) (get btres :stderr))))))
        (def rd-pos (common/path-join c-cache-dir "fido-rd.bin"))
        (def rd-neg (common/path-join c-cache-dir "kbd-rd.bin"))
        (when (not (common/file-exists? rd-pos)) (spit rd-pos "\x06\xd0\xf1\x09\x01\xa1\x01"))
        (when (not (common/file-exists? rd-neg)) (spit rd-neg "\x05\x01\x09\x06\xa1\x01"))
        (when (or (not= (get (common/run-proc [broker-bin "--match-hidraw-rd" rd-pos]) :exit-code) 0)
                  (= (get (common/run-proc [broker-bin "--match-hidraw-rd" rd-neg]) :exit-code) 0))
          (set sh-ok false)
          (array/push failures "kikko-fido2-broker --match-hidraw-rd positive/negative check failed"))))

    (def sys-cli-main-rel "resources/c/kikko-sys-cli-main.c")
    (when (and janet-inc janet-lib
               (common/file-exists? (common/path-join repo-root sys-cli-main-rel))
               (all |(common/file-exists? (common/path-join repo-root $)) cli-embedded-janet-rels))
      (def sys-cli-bin (common/path-join c-cache-dir "kikko-sys-cli"))
      (when (not (common/file-exists? sys-cli-bin))
        (def cli-hdr-path (common/path-join c-cache-dir "kikko-sys-cli-src.h"))
        (def chbuf @"")
        (defn push-c-arr [sym rel]
          (def src (slurp (common/path-join repo-root rel)))
          (buffer/push-string chbuf "static const unsigned char " sym "[] = {")
          (for i 0 (length src)
            (when (= (% i 16) 0) (buffer/push-string chbuf "\n  "))
            (buffer/push-string chbuf (string/format "0x%02x, " (get src i))))
          (buffer/push-string chbuf "0x00\n};\n\n"))
        (push-c-arr "kikko_json_janet_src" "scripts/lib/json.janet")
        (push-c-arr "kikko_ctl_janet_src" "resources/bin/kikko-ctl.janet")
        (push-c-arr "kikko_doctor_janet_src" "resources/bin/kikko-doctor.janet")
        (push-c-arr "kikko_zellij_send_keys_janet_src" "resources/bin/zellij-send-keys.janet")
        (spit cli-hdr-path chbuf)
        (def tmp-bin (string sys-cli-bin ".tmp-" atomic-tag))
        (def scres
          (common/run-proc
            [cc-bin "-std=c11" "-O2" "-Wall" "-Wextra" "-Werror"
             (string "-I" c-cache-dir) (string "-I" janet-inc)
             sys-cli-main-rel janet-lib "-lm" "-lpthread" "-ldl" "-o" tmp-bin]
            :cwd repo-root))
        (if (= (get scres :exit-code) 0)
          (os/rename tmp-bin sys-cli-bin)
          (do
            (try (os/rm tmp-bin) ([_] nil))
            (set sh-ok false)
            (array/push failures
              (string cc-bin " " sys-cli-main-rel ":\n" (string/trim (get scres :stderr)))))))
      (when (common/file-exists? sys-cli-bin)
        (++ c-built-count)
        (def sctres (common/run-proc [sys-cli-bin "--self-test-all"] :cwd repo-root))
        (when (not= (get sctres :exit-code) 0)
          (set sh-ok false)
          (array/push failures
            (string "kikko-sys-cli --self-test-all:\n"
                    (string/trim (string (get sctres :stdout) (get sctres :stderr))))))))

    (def vm-cli-main-rel "resources/c/kikko-vm-cli-main.c")
    (when (and janet-inc janet-lib
               (common/file-exists? (common/path-join repo-root vm-cli-main-rel))
               (all |(common/file-exists? (common/path-join repo-root $)) vm-embedded-janet-rels))
      (def vm-cli-bin (common/path-join c-cache-dir "kikko-vm-cli"))
      (when (not (common/file-exists? vm-cli-bin))
        (def vm-hdr-path (common/path-join c-cache-dir "kikko-vm-cli-src.h"))
        (def vhbuf @"")
        (defn push-vm-arr [sym rel]
          (def src (slurp (common/path-join repo-root rel)))
          (buffer/push-string vhbuf "static const unsigned char " sym "[] = {")
          (for i 0 (length src)
            (when (= (% i 16) 0) (buffer/push-string vhbuf "\n  "))
            (buffer/push-string vhbuf (string/format "0x%02x, " (get src i))))
          (buffer/push-string vhbuf "0x00\n};\n\n"))
        (push-vm-arr "kikko_vm_launch_janet_src" "resources/bin/kikko-vm-launch.janet")
        (push-vm-arr "kikko_vm_tools_janet_src" "resources/bin/kikko-vm-tools.janet")
        (push-vm-arr "kikko_vsock_cli_janet_src" "resources/bin/kikko-vsock-cli.janet")
        (spit vm-hdr-path vhbuf)
        (def tmp-bin (string vm-cli-bin ".tmp-" atomic-tag))
        (def vcres
          (common/run-proc
            [cc-bin "-std=c11" "-O2" "-Wall" "-Wextra" "-Werror" "-Iresources/c"
             (string "-I" c-cache-dir) (string "-I" janet-inc)
             vm-cli-main-rel janet-lib "-lm" "-lpthread" "-ldl" "-o" tmp-bin]
            :cwd repo-root))
        (if (= (get vcres :exit-code) 0)
          (os/rename tmp-bin vm-cli-bin)
          (do
            (try (os/rm tmp-bin) ([_] nil))
            (set sh-ok false)
            (array/push failures
              (string cc-bin " " vm-cli-main-rel " (host):\n" (string/trim (get vcres :stderr)))))))
      (when (common/file-exists? vm-cli-bin)
        (++ c-built-count)
        (def vctres (common/run-proc [vm-cli-bin "--self-test-all"] :cwd repo-root))
        (when (not= (get vctres :exit-code) 0)
          (set sh-ok false)
          (array/push failures
            (string "kikko-vm-cli --self-test-all:\n"
                    (string/trim (string (get vctres :stdout) (get vctres :stderr))))))))

    (when (and janet-inc janet-lib
               (common/file-exists? (common/path-join repo-root vm-cli-main-rel))
               (common/file-exists? (common/path-join repo-root guest-ipc-janet-rel)))
      (def guest-bin (common/path-join c-cache-dir "kikko-guest-ipc"))
      (when (not (common/file-exists? guest-bin))
        (def ghdr-path (common/path-join c-cache-dir "kikko-guest-ipc-src.h"))
        (def gsrc (slurp (common/path-join repo-root guest-ipc-janet-rel)))
        (def ghbuf @"static const unsigned char kikko_guest_ipc_janet_src[] = {")
        (for i 0 (length gsrc)
          (when (= (% i 16) 0) (buffer/push-string ghbuf "\n  "))
          (buffer/push-string ghbuf (string/format "0x%02x, " (get gsrc i))))
        (buffer/push-string ghbuf "0x00\n};\n")
        (spit ghdr-path ghbuf)
        (def tmp-bin (string guest-bin ".tmp-" atomic-tag))
        (def gcres
          (common/run-proc
            [cc-bin "-std=c11" "-O2" "-Wall" "-Wextra" "-Werror" "-DKIKKO_GUEST_IPC_ONLY" "-Iresources/c"
             (string "-I" c-cache-dir) (string "-I" janet-inc)
             vm-cli-main-rel janet-lib "-lm" "-lpthread" "-ldl" "-o" tmp-bin]
            :cwd repo-root))
        (if (= (get gcres :exit-code) 0)
          (os/rename tmp-bin guest-bin)
          (do
            (try (os/rm tmp-bin) ([_] nil))
            (set sh-ok false)
            (array/push failures
              (string cc-bin " " vm-cli-main-rel " (guest):\n" (string/trim (get gcres :stderr)))))))
      (when (common/file-exists? guest-bin)
        (++ c-built-count)
        (def gctres (common/run-proc [guest-bin "--self-test-all"] :cwd repo-root))
        (when (not= (get gctres :exit-code) 0)
          (set sh-ok false)
          (array/push failures
            (string "kikko-guest-ipc --self-test-all:\n"
                    (string/trim (string (get gctres :stdout) (get gctres :stderr)))))))))

  (if sh-ok
    (log (string "[PASS] [2/5] shell & ipc-c: checked " (length sh-files) " .sh file(s)"
                 (if shellcheck-bin " (bash -n + shellcheck)" " (bash -n)")
                 (if (> c-built-count 0)
                   (string " + " c-built-count " C/Janet IPC binaries (-Werror + --self-test).")
                   ".")))
    (eprint "[FAIL] [2/5] shell & ipc-c check failed."))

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
  # [5/5] Pure-Nix & mock-module evaluation (`tests/eval.nix`) + doc-sync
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
          (when-let [ctl-jdn-str (get parsed "ctlJdn")]
            (def ctl-env (dofile (common/path-join repo-root "resources/bin/kikko-ctl.janet")))
            (def parse-jdn-fn (get-in ctl-env ['parse-jdn :value]))
            (def validate-fn  (get-in ctl-env ['validate-ctl-config :value]))
            (def [vtag vres]
              (try
                (validate-fn (parse-jdn-fn ctl-jdn-str))
                ([perr] [:err (string "parse-jdn failed: " perr)])))
            (when (not= vtag :ok)
              (set eval-ok false)
              (array/push failures
                (string "hostMod /etc/kikko/ctl.jdn failed validate-ctl-config: " vres)))))
        (each f (get parsed "failed" @[])
          (array/push failures
            (string "tests/eval.nix [" (get f "name") "]: expected "
                    (json/encode (get f "expected")) ", got "
                    (json/encode (get f "result"))))))))

  (def docs-res (docs/check-repo-docs repo-root))
  (when (not (get docs-res :ok))
    (each err (get docs-res :errors)
      (array/push failures (string "docs: " err))))

  (def nvim-res (nvim-check/check-repo-nvim repo-root))
  (when (not (get nvim-res :ok))
    (each err (get nvim-res :errors)
      (array/push failures (string "nvim: " err))))

  (def helix-res (helix-check/check-repo-helix repo-root))
  (when (not (get helix-res :ok))
    (each err (get helix-res :errors)
      (array/push failures (string "helix: " err))))

  (def hypr-res (hypr-check/check-repo-hypr repo-root))
  (when (not (get hypr-res :ok))
    (each err (get hypr-res :errors)
      (array/push failures (string "hypr: " err))))

  (def gomplate-res (gomplate-check/check-repo-gomplate repo-root :contexts eval-gomplate-ctxs))
  (when (not (get gomplate-res :ok))
    (each err (get gomplate-res :errors)
      (array/push failures (string "gomplate: " err))))

  # Optional full Nixpkgs 6-topology + packages/checks `.drvPath` matrix when `--flake` is requested
  (when (and run-flake? (common/file-exists? (common/path-join repo-root "flake.lock")))
    (def offline-args
      (if (or (> (length store-args) 0) (truthy? (os/getenv "KIKKO_OFFLINE")))
        @["--offline"]
        @[]))
    (def matrix-res
      (common/run-proc
        (array/concat @["nix" "--extra-experimental-features" "nix-command flakes"]
                      store-args
                      offline-args
                      @["eval" "--impure" "--json" "--expr" "import ./tests/flake-matrix.nix {}"])
        :cwd repo-root))
    (if (not= (get matrix-res :exit-code) 0)
      (array/push failures
        (string "tests/flake-matrix.nix:\n" (string/trim (get matrix-res :stderr))))
      (do
        (def mparsed (json/decode (get matrix-res :stdout)))
        (def expected-drv-keys
          ["bcachefsGrub" "limineSecBoot" "zfsNative" "xfsThinLvmCryptenroll"
           "detachedHeaderDualDisk" "omniRoboticsAndCrosvmGpu"
           "ext4LvmDoasPamWindowsKvm" "lanAppVms" "airgapCustomCacheAndMapper"
           "minimalHostNoVms" "minimalHostHypervisor"
           "sourceOnlyWorkstation" "sourceOverlayBundle"
           "guestSourceBundle" "fastBootstrapFallback"
           "portableAutoCpuNvidiaOpenBalanced" "kernelMatrixCacheHitParity"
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
           "devShellX86" "verifyShellX86" "devShellAarch64" "verifyShellAarch64"])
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
                       (length expected-drv-keys) " real-Nixpkgs .drvPath closures + workstation guard."))))))

  (if (and eval-ok (get docs-res :ok) (get nvim-res :ok) (get helix-res :ok) (get hypr-res :ok) (get gomplate-res :ok))
    (log (string "[PASS] [5/5] eval, docs, gomplate, nvim, helix & hypr: " eval-passed-count "/" eval-passed-count
                 " Nix assertions + " (get gomplate-res :tmpl-count) " .tmpl + "
                 (get docs-res :md-count) " Markdown docs + "
                 (get nvim-res :fnl-count) " Neovim Fennel + "
                 (get helix-res :file-count) " Helix/Steel + "
                 (get hypr-res :theme-count) " themes verified."))
    (eprint "[FAIL] [5/5] eval, docs, gomplate, nvim, helix & hypr check failed."))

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
