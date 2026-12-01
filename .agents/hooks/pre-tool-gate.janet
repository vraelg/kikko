#!/usr/bin/env janet
# .agents/hooks/pre-tool-gate.janet
# Antigravity PreToolUse hook:
#   1. Shadow-tests candidate `.nix` (AST parse + RFC 145 nixdoc), `.janet` (reader syntax),
#      and `.sh` (`bash -n`) edits BEFORE `edit_file` or `write_file` mutates the workspace.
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
                             (string/trim (get res :stderr)))})))))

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

(defn- extract-subshell-bodies
  "Extract command bodies inside unquoted/double-quoted `$(...)`, backticks, and unquoted `(...)` subshells recursively."
  [cmd]
  (def out @[])
  (def n (length cmd))
  (var i 0)
  (var quote nil)
  (while (< i n)
    (def b (get cmd i))
    (cond
      (= quote :single)
      (if (= b (chr "'"))
        (do (set quote nil) (++ i))
        (++ i))

      (= quote :double)
      (cond
        (and (= b (chr "\\")) (< (+ i 1) n))
        (+= i 2)

        (= b (chr "\""))
        (do (set quote nil) (++ i))

        (and (= b (chr "$")) (< (+ i 1) n) (= (get cmd (+ i 1)) (chr "(")))
        (do
          (var depth 1)
          (var j (+ i 2))
          (var sq nil)
          (while (and (< j n) (> depth 0))
            (def c (get cmd j))
            (cond
              (= sq :single) (if (= c (chr "'")) (set sq nil) nil)
              (= sq :double) (cond (and (= c (chr "\\")) (< (+ j 1) n)) (++ j) (= c (chr "\"")) (set sq nil) nil)
              (and (= c (chr "\\")) (< (+ j 1) n)) (++ j)
              (= c (chr "'")) (set sq :single)
              (= c (chr "\"")) (set sq :double)
              (= c (chr "(")) (++ depth)
              (= c (chr ")")) (-- depth))
            (++ j))
          (def body (string/slice cmd (+ i 2) (if (= depth 0) (- j 1) j)))
          (array/push out body)
          (each nested (extract-subshell-bodies body) (array/push out nested))
          (set i j))

        (= b (chr "`"))
        (do
          (var j (+ i 1))
          (while (and (< j n) (not= (get cmd j) (chr "`")))
            (when (and (= (get cmd j) (chr "\\")) (< (+ j 1) n)) (++ j))
            (++ j))
          (def body (string/slice cmd (+ i 1) j))
          (array/push out body)
          (each nested (extract-subshell-bodies body) (array/push out nested))
          (set i (if (< j n) (+ j 1) j)))

        (++ i))

      # Unquoted mode
      (and (= b (chr "\\")) (< (+ i 1) n))
      (+= i 2)

      (= b (chr "'"))
      (do (set quote :single) (++ i))

      (= b (chr "\""))
      (do (set quote :double) (++ i))

      (or (and (= b (chr "$")) (< (+ i 1) n) (= (get cmd (+ i 1)) (chr "(")))
          (= b (chr "(")))
      (do
        (def start-inner (if (= b (chr "$")) (+ i 2) (+ i 1)))
        (var depth 1)
        (var j start-inner)
        (var sq nil)
        (while (and (< j n) (> depth 0))
          (def c (get cmd j))
          (cond
            (= sq :single) (if (= c (chr "'")) (set sq nil) nil)
            (= sq :double) (cond (and (= c (chr "\\")) (< (+ j 1) n)) (++ j) (= c (chr "\"")) (set sq nil) nil)
            (and (= c (chr "\\")) (< (+ j 1) n)) (++ j)
            (= c (chr "'")) (set sq :single)
            (= c (chr "\"")) (set sq :double)
            (= c (chr "(")) (++ depth)
            (= c (chr ")")) (-- depth))
          (++ j))
        (def body (string/slice cmd start-inner (if (= depth 0) (- j 1) j)))
        (array/push out body)
        (each nested (extract-subshell-bodies body) (array/push out nested))
        (set i j))

      (= b (chr "`"))
      (do
        (var j (+ i 1))
        (while (and (< j n) (not= (get cmd j) (chr "`")))
          (when (and (= (get cmd j) (chr "\\")) (< (+ j 1) n)) (++ j))
          (++ j))
        (def body (string/slice cmd (+ i 1) j))
        (array/push out body)
        (each nested (extract-subshell-bodies body) (array/push out nested))
        (set i (if (< j n) (+ j 1) j)))

      (++ i)))
  out)

(defn- lex-all-shell-segments
  "Tokenize `cmd` plus any nested `$(...)`, backtick, and `(...)` subshell command segments."
  [cmd]
  (def all-segs (lex-shell-segments cmd))
  (each sub (extract-subshell-bodies cmd)
    (each s (lex-shell-segments sub)
      (array/push all-segs s)))
  all-segs)

(defn- cmd-has-file-redirect?
  "Return true if `cmd` contains an unquoted `>` or `>>` output redirection to a file (ignoring `>/dev/null` and fd dups like `2>&1`)."
  [cmd]
  (def n (length cmd))
  (var i 0)
  (var quote nil)
  (var found false)
  (while (and (< i n) (not found))
    (def b (get cmd i))
    (cond
      (= quote :single) (do (when (= b (chr "'")) (set quote nil)) (++ i))
      (= quote :double)
      (cond
        (and (= b (chr "\\")) (< (+ i 1) n)) (+= i 2)
        (= b (chr "\"")) (do (set quote nil) (++ i))
        (++ i))
      (and (= b (chr "\\")) (< (+ i 1) n)) (+= i 2)
      (= b (chr "'")) (do (set quote :single) (++ i))
      (= b (chr "\"")) (do (set quote :double) (++ i))
      (= b (chr ">"))
      (do
        (var j (+ i 1))
        (when (and (< j n) (= (get cmd j) (chr ">"))) (++ j))
        # Only treat `>&` as an FD duplication when immediately followed by a digit or `-` (e.g. `2>&1`, `>&-`).
        # `>&file` in Bash redirects stdout+stderr to `file` and MUST be treated as a file redirect!
        (var is-fd-dup? false)
        (when (and (< j n) (= (get cmd j) (chr "&")))
          (def after-amp (+ j 1))
          (if (and (< after-amp n)
                   (let [c (get cmd after-amp)]
                     (or (= c (chr "-")) (and (>= c (chr "0")) (<= c (chr "9"))))))
            (do (set is-fd-dup? true) (set i after-amp))
            (set j after-amp)))
        (when (not is-fd-dup?)
          (while (and (< j n) (or (= (get cmd j) (chr " ")) (= (get cmd j) (chr "\t")))) (++ j))
          (def target-tail (string/slice cmd j (min n (+ j 10))))
          (def is-dev-null?
            (and (string/has-prefix? "/dev/null" target-tail)
                 (or (<= (length target-tail) 9)
                     (let [c (get target-tail 9)]
                       (or (= c (chr " ")) (= c (chr "\t")) (= c (chr ";"))
                           (= c (chr "&")) (= c (chr "|")) (= c (chr ")")) (= c (chr ">")))))))
          (when (not is-dev-null?)
            (set found true))
          (set i j)))
      (++ i)))
  found)

(defn- segment-mutates-files?
  "Return true if a non-commit shell segment invokes a file-mutating command."
  [toks]
  (when (= (length toks) 0) (break false))
  (var i 0)
  (while (< i (length toks))
    (def t (get toks i))
    (def tb (path-basename t))
    (cond
      (or (= tb "sudo") (= tb "doas") (= tb "env") (= tb "command")) (++ i)
      (and (not (string/has-prefix? "-" t)) (truthy? (string/find "=" t))) (++ i)
      (break)))
  (when (>= i (length toks)) (break false))
  (def prog (path-basename (get toks i)))
  (def rest-args (array/slice toks (+ i 1)))
  (cond
    (or (= prog "tee") (= prog "cp") (= prog "mv") (= prog "rm") (= prog "touch")
        (= prog "install") (= prog "truncate") (= prog "dd") (= prog "patch")
        (= prog "chmod") (= prog "chown") (= prog "mkdir") (= prog "rmdir") (= prog "ln"))
    true

    (or (= prog "sed") (= prog "perl"))
    (truthy? (some |(or (= $ "-i") (string/has-prefix? "-i" $) (= $ "--in-place")) rest-args))

    (= prog "git")
    (let [g (segment-git-command toks)
          sub (and g (get g :subcmd))]
      (truthy? (or (= sub "apply") (= sub "am") (= sub "checkout") (= sub "restore")
                   (= sub "reset") (= sub "clean") (= sub "rm") (= sub "mv") (= sub "cherry-pick"))))

    false))

(defn- segment-is-destructive-git?
  "Return true if a tokenized git command invokes destructive worktree wipes (`reset --hard`, `clean -f`, `checkout --`/`.`/`-f`, `restore` worktree, `switch -f`)."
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
    (truthy?
      (some (fn [a]
              (or (= a "--") (= a ".") (= a "--force") (short-flag-contains? a (chr "f"))))
            sargs))

    "switch"
    (truthy?
      (some (fn [a]
              (or (= a "--force") (= a "--discard-changes") (short-flag-contains? a (chr "f"))))
            opts))

    "restore"
    (let [has-staged? (truthy? (some |(or (= $ "--staged") (short-flag-contains? $ (chr "S"))) opts))
          has-worktree? (truthy? (some |(or (= $ "--worktree") (short-flag-contains? $ (chr "W"))) opts))
          has-help? (truthy? (some |(or (= $ "--help") (= $ "-h")) opts))]
      # `git restore <file>` overwrites the worktree by default unless ONLY `--staged`/`-S` is passed
      (and (not has-help?) (or has-worktree? (not has-staged?))))

    false))

(defn- cmd-invokes-git-commit?
  "Tokenize shell compound commands (including nested subshells) respecting quotes/escapes and check each segment."
  [cmd]
  (truthy? (some segment-invokes-git-commit? (lex-all-shell-segments cmd))))

(defn- handle-run-command
  [repo-root args]
  (def cmd (or (get args "CommandLine") ""))
  (def segs (lex-all-shell-segments cmd))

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

  # 3. Block compound commands mixing file mutations with `git commit` (prevents mutating after pre-check)
  (def has-commit? (truthy? (some segment-invokes-git-commit? segs)))
  (when (and has-commit?
             (or (cmd-has-file-redirect? cmd)
                 (some segment-mutates-files? segs)))
    (emit-and-exit
      {:decision "deny"
       :reason "Blocked compound command mixing file mutation with `git commit`: mutate files first, run `janet scripts/verify.janet`, then execute `git commit` standalone."}))

  # 4. Gate `git commit` on passing `janet scripts/verify.janet`
  (when has-commit?
    (def wt (common/worktree-state repo-root))
    (when (not (get wt :git-ok true))
      (emit-and-exit
        {:decision "deny"
         :reason "Blocked `git commit`: `git status` failed while computing verification digest."}))
    (def stamp (common/read-verify-stamp repo-root))
    (when (or (nil? stamp) (not= (get stamp "digest") (get wt :digest)))
      (def vres (common/run-proc ["janet" "scripts/verify.janet"] :cwd repo-root))
      (when (not= (get vres :exit-code) 0)
        (emit-and-exit
          {:decision "deny"
           :reason (string "Blocked `git commit` because `janet scripts/verify.janet` failed:\n"
                           (string/trim (string (get vres :stdout) "\n" (get vres :stderr))))}))))

  (emit-and-exit {:decision "allow"}))

(defn- run-self-test
  []
  (assert (truthy? (some segment-uses-no-verify? (lex-all-shell-segments "echo $(git commit --no-verify -m x)")))
          "must detect --no-verify inside $() subshell")
  (assert (truthy? (some segment-uses-no-verify? (lex-all-shell-segments "echo `git commit -nm x`")))
          "must detect -n inside backtick subshell")
  (assert (truthy? (some segment-is-destructive-git? (lex-all-shell-segments "git restore flake.nix")))
          "must flag worktree `git restore <file>`")
  (assert (not (truthy? (some segment-is-destructive-git? (lex-all-shell-segments "git restore --staged flake.nix"))))
          "must allow index-only `git restore --staged`")
  (assert (truthy? (some segment-is-destructive-git? (lex-all-shell-segments "(git checkout .)")))
          "must flag `git checkout .` inside subshell")
  (assert (truthy? (some segment-is-destructive-git? (lex-all-shell-segments "git switch -f main")))
          "must flag `git switch -f`")
  (assert (cmd-has-file-redirect? "echo x > foo.nix && git commit -m x")
          "must flag redirect mixed with git commit")
  (assert (cmd-has-file-redirect? "echo x >&foo.nix && git commit -m x")
          "must flag bash >&file redirect mixed with git commit")
  (assert (cmd-has-file-redirect? "echo x >/dev/null.nix && git commit -m x")
          "must flag /dev/null.nix prefix trick")
  (assert (not (cmd-has-file-redirect? "git commit -m 'a > b' 2>&1 >/dev/null"))
          "must ignore quoted '>' and /dev/null / fd dups")
  (assert (truthy? (some segment-mutates-files? (lex-all-shell-segments "sed -i 's/a/b/' x && git commit -m x")))
          "must flag sed -i mixed with git commit")
  (print "pre-tool-gate.janet self-test passed")
  0)

(defn main
  [& args]
  (when (truthy? (find |(= $ "--self-test") args))
    (os/exit (run-self-test)))
  (def raw-in (or (file/read stdin :all) ""))
  (when (= (string/trim (string raw-in)) "")
    (emit-and-exit {:decision "allow"}))

  (def payload
    (try
      (json/decode (string raw-in))
      ([_] nil)))
  (when (not (or (struct? payload) (table? payload)))
    (emit-and-exit
      {:decision "deny"
       :reason "PreToolUse hook failed closed: malformed or non-object JSON payload on stdin."}))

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
