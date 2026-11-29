#!/usr/bin/env janet
# .agents/hooks/pre-tool-gate.janet
# Antigravity PreToolUse hook:
#   1. Shadow-tests candidate `.nix` (AST parse + RFC 145 nixdoc), `.janet` (reader syntax),
#      `.sh` (`bash -n`), and `.c` (`cc -fsyntax-only -Wall -Wextra -Werror` when `cc` exists)
#      edits BEFORE `edit_file` or `write_file` mutates the workspace.
#   2. Enforces Clanker Constitution "Protect existing work" & "Verify reality" on `run_command`
#      (blocks `--no-verify`, prompts on destructive Git wipes, and gates `git commit` on `verify.janet`).

(import ../../scripts/lib/common)
(import ../../scripts/lib/json)
(import ../../scripts/check-nixdoc :as nixdoc)

(defn- emit-and-exit
  [payload]
  (print (json/encode payload))
  (os/exit 0))

(defn- replace-all-literal
  "Replace every literal occurrence of `target` with `replacement` in `src`."
  [src target replacement]
  (when (= target "")
    (break nil))
  (def first-pos (string/find target src))
  (when (nil? first-pos)
    (break nil))
  (def buf @"")
  (var pos 0)
  (def tlen (length target))
  (while true
    (def idx (string/find target src pos))
    (if (nil? idx)
      (do
        (buffer/push-string buf (string/slice src pos))
        (break))
      (do
        (buffer/push-string buf (string/slice src pos idx))
        (buffer/push-string buf replacement)
        (set pos (+ idx tlen)))))
  (string buf))

(defn- resolve-repo-rel
  "If `raw-path` lies inside `repo-root`, return its relative path; otherwise nil."
  [repo-root raw-path]
  (when (or (nil? raw-path) (= raw-path ""))
    (break nil))
  (def root-real (or (try (os/realpath repo-root) ([_] nil)) repo-root))
  (def root-prefix (string root-real "/"))
  (def abs-candidate
    (if (string/has-prefix? "/" raw-path)
      raw-path
      (common/path-join (os/cwd) raw-path)))
  # Walk up to nearest existing ancestor so new files in new subdirectories resolve accurately
  (var cur abs-candidate)
  (def tail @[])
  (while (and (not= cur "/") (not= cur ".") (nil? (os/stat cur)))
    (def parts (string/split "/" cur))
    (array/push tail (last parts))
    (def next-cur (common/parent-dir cur))
    (when (= next-cur cur) (break))
    (set cur next-cur))
  (def real-base (or (try (os/realpath cur) ([_] nil)) cur))
  (def norm-abs
    (if (= (length tail) 0)
      real-base
      (common/path-join real-base ;(reverse tail))))
  (if (string/has-prefix? root-prefix norm-abs)
    (string/slice norm-abs (length root-prefix))
    nil))

(defn- shadow-verify-candidate
  "Validate proposed file contents in `/tmp` before allowing `write_file` or `edit_file`."
  [repo-root rel-path candidate]
  (cond
    # 1. Nix files: real `nix-instantiate --parse` + in-process RFC 145 `nixdoc` check
    (string/has-suffix? ".nix" rel-path)
    (do
      (def tmp-file
        (string "/tmp/kikko-shadow-" (common/unique-tmp-tag) ".nix"))
      (defer (try (os/rm tmp-file) ([_] nil))
        (spit tmp-file candidate)
        (def store-args (common/nix-store-args))
        (def argv (array/concat @["nix-instantiate"] store-args @["--parse" tmp-file]))
        (def res (common/run-proc argv :cwd repo-root))
        (when (not= (get res :exit-code) 0)
          (emit-and-exit
            {:decision "deny"
             :reason (string "PreToolUse shadow `nix-instantiate --parse` failed for `"
                             rel-path "` (file left untouched):\n"
                             (string/trim (get res :stderr)))}))
        (def doc-res
          (nixdoc/check-nix-source rel-path candidate
            :require-module-doc (not= rel-path "flake.nix")))
        (when (not (get doc-res :ok))
          (emit-and-exit
            {:decision "deny"
             :reason (string "PreToolUse shadow `nixdoc` check failed for `"
                             rel-path "` (file left untouched):\n  - "
                             (string/join (get doc-res :errors) "\n  - "))}))))

    # 2. Janet scripts: in-process `flycheck` (syntax + full compile + arity + relative imports)
    (string/has-suffix? ".janet" rel-path)
    (do
      (def tmp-file
        (string "/tmp/kikko-shadow-" (common/unique-tmp-tag) ".janet"))
      (defer (try (os/rm tmp-file) ([_] nil))
        (spit tmp-file candidate)
        (def err-buf @"")
        (var thrown nil)
        (try
          (with-dyns [*err* err-buf]
            (flycheck tmp-file :source (common/path-join repo-root rel-path)))
          ([e] (set thrown (string e))))
        (def err-msg (string/trim (string (if thrown (string thrown "\n") "") (string err-buf))))
        (when (not= err-msg "")
          (emit-and-exit
            {:decision "deny"
             :reason (string "PreToolUse shadow Janet `flycheck` failed for `"
                             rel-path "` (file left untouched):\n" err-msg)}))))

    # 3. Shell scripts: `bash -n` syntax check
    (string/has-suffix? ".sh" rel-path)
    (do
      (def tmp-file
        (string "/tmp/kikko-shadow-" (common/unique-tmp-tag) ".sh"))
      (defer (try (os/rm tmp-file) ([_] nil))
        (spit tmp-file candidate)
        (def res (common/run-proc ["bash" "-n" tmp-file] :cwd repo-root))
        (when (not= (get res :exit-code) 0)
          (emit-and-exit
            {:decision "deny"
             :reason (string "PreToolUse shadow `bash -n` check failed for `"
                             rel-path "` (file left untouched):\n"
                             (string/trim (get res :stderr)))}))))

    # 4. C sources & headers: `-std=c11 -fsyntax-only -Wall -Wextra -Werror` when a C compiler is on PATH
    (or (string/has-suffix? ".c" rel-path) (string/has-suffix? ".h" rel-path))
    (when-let [cc-bin (or (common/which "cc") (common/which "gcc") (common/which "clang"))]
      (def is-hdr? (string/has-suffix? ".h" rel-path))
      (def tmp-dir (string "/tmp/kikko-shadow-c-" (common/unique-tmp-tag)))
      (def tmp-file (string tmp-dir (if is-hdr? "/candidate.h" "/candidate.c")))
      (def tmp-stub (string tmp-dir "/hdr-check.c"))
      (def tmp-hdr (string tmp-dir "/kikko-fido2-broker-src.h"))
      (def tmp-cli-hdr (string tmp-dir "/kikko-sys-cli-src.h"))
      (def tmp-vm-hdr (string tmp-dir "/kikko-vm-cli-src.h"))
      (def tmp-guest-hdr (string tmp-dir "/kikko-guest-ipc-src.h"))
      (def uses-janet? (truthy? (string/find "<janet.h>" candidate)))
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
      (when (or (not uses-janet?) janet-inc)
        (os/mkdir tmp-dir)
        (defer (do
                 (try (os/rm tmp-file) ([_] nil))
                 (try (os/rm tmp-stub) ([_] nil))
                 (try (os/rm tmp-hdr) ([_] nil))
                 (try (os/rm tmp-cli-hdr) ([_] nil))
                 (try (os/rm tmp-vm-hdr) ([_] nil))
                 (try (os/rm tmp-guest-hdr) ([_] nil))
                 (try (os/rmdir tmp-dir) ([_] nil)))
          (spit tmp-hdr "static const unsigned char kikko_fido2_broker_janet_src[] = {0x00};\n")
          (spit tmp-cli-hdr
                (string "static const unsigned char kikko_json_janet_src[] = {0x00};\n"
                        "static const unsigned char kikko_ctl_janet_src[] = {0x00};\n"
                        "static const unsigned char kikko_doctor_janet_src[] = {0x00};\n"
                        "static const unsigned char kikko_zellij_send_keys_janet_src[] = {0x00};\n"))
          (spit tmp-vm-hdr
                (string "static const unsigned char kikko_vm_launch_janet_src[] = {0x00};\n"
                        "static const unsigned char kikko_vm_tools_janet_src[] = {0x00};\n"
                        "static const unsigned char kikko_vsock_cli_janet_src[] = {0x00};\n"))
          (spit tmp-guest-hdr
                "static const unsigned char kikko_guest_ipc_janet_src[] = {0x00};\n")
          (spit tmp-file candidate)
          (when is-hdr?
            (spit tmp-stub "#define _GNU_SOURCE\n#include \"candidate.h\"\nint kikko_hdr_syntax_probe(void) { return 0; }\n"))
          (def argv @[cc-bin "-std=c11" "-fsyntax-only" "-Wall" "-Wextra" "-Werror"
                      (string "-I" tmp-dir)
                      (string "-I" (common/path-join repo-root "resources/c"))])
          (if uses-janet?
            (array/push argv (string "-I" janet-inc))
            (array/push argv "-pedantic"))
          (array/push argv (if is-hdr? tmp-stub tmp-file))
          (def res (common/run-proc argv :cwd repo-root))
          (when (not= (get res :exit-code) 0)
            (emit-and-exit
              {:decision "deny"
               :reason (string "PreToolUse shadow C check failed for `"
                               rel-path "` (file left untouched):\n"
                               (string/trim (get res :stderr)))}))))))

  (emit-and-exit {:decision "allow"}))

(defn- handle-file-mutation
  [repo-root tool-name args]
  (def target-path (get args "Path"))
  (def rel-path (resolve-repo-rel repo-root target-path))
  # Allow edits outside the repository (e.g. Antigravity artifacts / scratch directory)
  (when (nil? rel-path)
    (emit-and-exit {:decision "allow"}))

  (def candidate
    (cond
      (= tool-name "write_file")
      (do
        (def content (or (get args "Content") ""))
        (if (and (= (get args "Append") true) (common/file-exists? target-path))
          (string (slurp target-path) content)
          content))

      (= tool-name "edit_file")
      (if (not (common/file-exists? target-path))
        nil
        (replace-all-literal
          (slurp target-path)
          (or (get args "Target") "")
          (or (get args "Replacement") "")))

      nil))

  # If edit_file Target did not match, let the tool report its native diagnostic
  (when (nil? candidate)
    (emit-and-exit {:decision "allow"}))

  (shadow-verify-candidate repo-root rel-path candidate))

(defn- path-basename
  [s]
  (var last-slash -1)
  (for i 0 (length s)
    (when (= (get s i) (chr "/"))
      (set last-slash i)))
  (if (>= last-slash 0) (string/slice s (+ last-slash 1)) s))

(defn- lex-shell-segments
  "Quote- and escape-aware POSIX shell tokenizer returning an array of command token arrays split on `&&`, `||`, `;`, `|`, `&`, and newlines."
  [cmd]
  (def segs @[])
  (var cur-seg @[])
  (var buf @"")
  (var in-word false)
  (var quote nil) # nil, :single, or :double
  (def n (length cmd))
  (var i 0)

  (defn flush-word []
    (when in-word
      (array/push cur-seg (string buf))
      (buffer/clear buf)
      (set in-word false)))

  (defn flush-seg []
    (flush-word)
    (when (> (length cur-seg) 0)
      (array/push segs cur-seg)
      (set cur-seg @[])))

  (while (< i n)
    (def b (get cmd i))
    (cond
      (= quote :single)
      (if (= b (chr "'"))
        (do (set quote nil) (++ i))
        (do (buffer/push-byte buf b) (++ i)))

      (= quote :double)
      (cond
        (and (= b (chr "\\")) (< (+ i 1) n))
        (let [nxt (get cmd (+ i 1))]
          (if (or (= nxt (chr "\"")) (= nxt (chr "\\")) (= nxt (chr "$")) (= nxt (chr "`")) (= nxt (chr "\n")))
            (do (when (not= nxt (chr "\n")) (buffer/push-byte buf nxt)) (+= i 2))
            (do (buffer/push-byte buf b) (++ i))))

        (= b (chr "\""))
        (do (set quote nil) (++ i))

        (do (buffer/push-byte buf b) (++ i)))

      # Unquoted mode
      (and (= b (chr "\\")) (< (+ i 1) n))
      (let [nxt (get cmd (+ i 1))]
        (if (= nxt (chr "\n"))
          (+= i 2)
          (do (set in-word true) (buffer/push-byte buf nxt) (+= i 2))))

      (= b (chr "'"))
      (do (set in-word true) (set quote :single) (++ i))

      (= b (chr "\""))
      (do (set in-word true) (set quote :double) (++ i))

      (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\r")))
      (do (flush-word) (++ i))

      (or (= b (chr "\n")) (= b (chr ";")))
      (do (flush-seg) (++ i))

      (or (= b (chr "&")) (= b (chr "|")))
      (do
        (flush-seg)
        (if (and (< (+ i 1) n) (= (get cmd (+ i 1)) b))
          (+= i 2)
          (++ i)))

      (do
        (set in-word true)
        (buffer/push-byte buf b)
        (++ i))))

  (flush-seg)
  segs)

(defn- segment-git-command
  "Parse a tokenized shell segment; if it invokes `git`, return `{:subcmd <str|nil> :git-args @[...] :sub-args @[...]}` else `nil`."
  [toks]
  (var i 0)
  # Skip leading env assignments (`FOO=bar`) and privilege wrappers (`sudo`, `doas`, `env`, `command`)
  (while (< i (length toks))
    (def t (get toks i))
    (def tb (path-basename t))
    (cond
      (or (= tb "sudo") (= tb "doas") (= tb "env") (= tb "command")) (++ i)
      (and (not (string/has-prefix? "-" t)) (truthy? (string/find "=" t))) (++ i)
      (break)))
  (when (or (>= i (length toks)) (not= (path-basename (get toks i)) "git"))
    (break nil))
  (++ i)
  (def git-args @[])
  # Skip global git flags (`-C <dir>`, `-c <k=v>`, `--git-dir <dir>`, `--work-tree <dir>`, `--no-pager`, etc.)
  (while (< i (length toks))
    (def t (get toks i))
    (cond
      (or (= t "-C") (= t "-c") (= t "--git-dir") (= t "--work-tree"))
      (do
        (array/push git-args t)
        (when (< (+ i 1) (length toks))
          (array/push git-args (get toks (+ i 1))))
        (+= i 2))

      (string/has-prefix? "-" t)
      (do
        (array/push git-args t)
        (++ i))

      (break)))
  (def subcmd (if (< i (length toks)) (get toks i) nil))
  (def sub-args (if (< (+ i 1) (length toks)) (array/slice toks (+ i 1)) @[]))
  {:subcmd subcmd :git-args git-args :sub-args sub-args})

(defn- short-flag-contains?
  "Return true when `tok` is a single-dash short option cluster (e.g. `-df`, `-n`) containing byte `ch`."
  [tok ch]
  (and (string/has-prefix? "-" tok)
       (not (string/has-prefix? "--" tok))
       (> (length tok) 1)
       (truthy? (find |(= $ ch) (string/slice tok 1)))))

(defn- flags-before-double-dash
  "Return option tokens in `args` appearing before any standalone `--` separator."
  [args]
  (def out @[])
  (each a args
    (when (= a "--") (break))
    (array/push out a))
  out)

(defn- commit-opt-list
  "Return actual option tokens of a git subcommand (skipping values of `-m`, `-F`, `-C`, `-c`, `-t`, etc. and stopping at `--`)."
  [sub-args]
  (def opts (flags-before-double-dash sub-args))
  (def out @[])
  (var i 0)
  (while (< i (length opts))
    (def a (get opts i))
    (if (or (= a "-m") (= a "--message") (= a "-F") (= a "--file")
            (= a "-C") (= a "-c") (= a "-t") (= a "--template"))
      (+= i 2)
      (do
        (array/push out a)
        (++ i))))
  out)

(defn- segment-invokes-git-commit?
  "Return true if a tokenized shell segment invokes `git [opts...] commit` (excluding real `--help` / `-h`)."
  [toks]
  (def g (segment-git-command toks))
  (when (or (nil? g) (not= (get g :subcmd) "commit"))
    (break false))
  (def real-opts (commit-opt-list (get g :sub-args)))
  (not (some |(or (= $ "--help") (= $ "-h")) real-opts)))

(defn- segment-uses-no-verify?
  "Return true if a hook-running git subcommand passes `--no-verify` (or `commit -n`) as a real option (never matching `git grep`/`git log` or commit messages)."
  [toks]
  (def g (segment-git-command toks))
  (when (nil? g) (break false))
  (def sub (get g :subcmd))
  (when (not (or (= sub "commit") (= sub "push") (= sub "merge")
                 (= sub "am") (= sub "cherry-pick") (= sub "rebase")))
    (break false))
  (def real-opts (commit-opt-list (get g :sub-args)))
  (truthy?
    (some (fn [a]
            (or (= a "--no-verify")
                (and (= sub "commit") (short-flag-contains? a (chr "n")))))
          real-opts)))

(defn- segment-is-destructive-git?
  "Return true if a tokenized git command invokes destructive worktree wipes (`reset --hard`, `clean -f`, `checkout --`, `restore --worktree`/`-W`)."
  [toks]
  (def g (segment-git-command toks))
  (when (nil? g) (break false))
  (def sub (get g :subcmd))
  (def sargs (get g :sub-args))
  (def opts (flags-before-double-dash sargs))
  (case sub
    "reset"
    (truthy? (some |(= $ "--hard") opts))

    "clean"
    (truthy? (some |(or (= $ "--force") (short-flag-contains? $ (chr "f"))) opts))

    "checkout"
    (truthy? (some |(= $ "--") sargs))

    "restore"
    (truthy? (some |(or (= $ "--worktree") (short-flag-contains? $ (chr "W"))) opts))

    false))

(defn- cmd-invokes-git-commit?
  "Tokenize shell compound commands respecting quotes/escapes and check each segment."
  [cmd]
  (some segment-invokes-git-commit? (lex-shell-segments cmd)))

(defn- handle-run-command
  [repo-root args]
  (def cmd (or (get args "CommandLine") ""))
  (def segs (lex-shell-segments cmd))

  # 1. Never allow bypassing Git/verification hooks (`--no-verify` or `git commit -n`)
  (when (some segment-uses-no-verify? segs)
    (emit-and-exit
      {:decision "deny"
       :reason "Blocked `--no-verify` / `git commit -n`: Kikko's AGENTS.md forbids bypassing verification hooks."}))

  # 2. Protect existing work: require explicit user confirmation on destructive Git wipes
  (when (some segment-is-destructive-git? segs)
    (emit-and-exit
      {:decision "force_ask"
       :reason "Destructive Git working-tree command detected ('Protect existing work'). Confirm with user?"}))

  # 3. Gate `git commit` on passing `janet scripts/verify.janet`
  (when (cmd-invokes-git-commit? cmd)
    (def wt (common/worktree-state repo-root))
    (def stamp (common/read-verify-stamp repo-root))
    (when (or (nil? stamp) (not= (get stamp "digest") (get wt :digest)))
      (def vres (common/run-proc ["janet" "scripts/verify.janet"] :cwd repo-root))
      (when (not= (get vres :exit-code) 0)
        (emit-and-exit
          {:decision "deny"
           :reason (string "Blocked `git commit` because `janet scripts/verify.janet` failed:\n"
                           (string/trim (string (get vres :stdout) "\n" (get vres :stderr))))}))))

  (emit-and-exit {:decision "allow"}))

(defn main
  [& _args]
  (def raw-in (or (file/read stdin :all) ""))
  (when (= (string/trim (string raw-in)) "")
    (emit-and-exit {:decision "allow"}))

  (def payload
    (try
      (json/decode (string raw-in))
      ([_] nil)))
  (when (nil? payload)
    (emit-and-exit {:decision "allow"}))

  (def repo-root (common/find-repo-root))
  (def tool-call (or (get payload "toolCall") @{}))
  (def tool-name (or (get tool-call "name") ""))
  (def tool-args (or (get tool-call "args") @{}))

  (cond
    (or (= tool-name "write_file") (= tool-name "edit_file"))
    (handle-file-mutation repo-root tool-name tool-args)

    (= tool-name "run_command")
    (handle-run-command repo-root tool-args)

    (emit-and-exit {:decision "allow"})))
