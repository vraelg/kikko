# scripts/lib/common.janet
# Shared filesystem, process, Nix sandbox store, and verification-stamp helpers.

(import ./json)

(defn path-join
  "Join path segments cleanly with forward slashes."
  [& parts]
  (var acc "")
  (each p parts
    (when (and p (not= p ""))
      (if (= acc "")
        (set acc p)
        (do
          (def left (if (string/has-suffix? "/" acc)
                      (string/slice acc 0 (- (length acc) 1))
                      acc))
          (def right (if (string/has-prefix? "/" p)
                       (string/slice p 1)
                       p))
          (set acc (string left "/" right))))))
  acc)

(defn parent-dir
  "Return the parent directory of an absolute or relative path."
  [p]
  (def clean
    (if (and (> (length p) 1) (string/has-suffix? "/" p))
      (string/slice p 0 (- (length p) 1))
      p))
  (var last-slash nil)
  (for i 0 (length clean)
    (when (= (get clean i) (chr "/"))
      (set last-slash i)))
  (cond
    (nil? last-slash) "."
    (= last-slash 0)  "/"
    (string/slice clean 0 last-slash)))

(defn file-exists?
  [p]
  (def st (os/stat p))
  (and (not (nil? st)) (= (get st :mode) :file)))

(defn dir-exists?
  [p]
  (def st (os/stat p))
  (and (not (nil? st)) (= (get st :mode) :directory)))

(defn find-repo-root
  "Locate the Kikko repository root (containing flake.nix and kikko.nix)."
  [&opt start-dir]
  (var cur (os/realpath (or start-dir (os/cwd))))
  (var found nil)
  (while (and cur (nil? found))
    (if (and (file-exists? (path-join cur "flake.nix"))
             (file-exists? (path-join cur "kikko.nix")))
      (set found cur)
      (do
        (def next-dir (parent-dir cur))
        (if (= next-dir cur)
          (set cur nil)
          (set cur next-dir)))))
  (or found (error "Could not locate Kikko repository root (flake.nix + kikko.nix)")))

(defn run-proc
  "Spawn a subprocess, capturing :exit-code, :stdout, and :stderr."
  [argv &named cwd stdin-str env]
  (def opts @{:out :pipe :err :pipe})
  (when stdin-str (put opts :in :pipe))
  (when cwd (put opts :cd cwd))
  (def proc
    (if env
      (os/spawn argv :pe (merge (os/environ) env opts))
      (os/spawn argv :p opts)))
  # Stream stdin and drain stdout/stderr concurrently via fibers to avoid pipe deadlocks
  (var out-str "")
  (var err-str "")
  (ev/gather
    (do
      (when stdin-str
        (try
          (do
            (:write (get proc :in) stdin-str)
            (:close (get proc :in)))
          ([_] (try (:close (get proc :in)) ([_] nil))))))
    (do (set out-str (or (:read (get proc :out) :all) "")))
    (do (set err-str (or (:read (get proc :err) :all) ""))))
  (:close (get proc :out))
  (:close (get proc :err))
  (def exit-code (os/proc-wait proc))
  {:exit-code exit-code
   :stdout (string out-str)
   :stderr (string err-str)})

(defn which
  "Locate an executable on PATH, returning its full path or nil."
  [bin-name]
  (def path-env (or (os/getenv "PATH") "/usr/local/bin:/usr/bin:/bin"))
  (var result nil)
  (each dir (string/split ":" path-env)
    (when (and (nil? result) (not= dir ""))
      (def candidate (path-join dir bin-name))
      (def st (os/stat candidate))
      (when (and st (= (get st :mode) :file)
                 (string/find "x" (or (get st :permissions) "")))
        (set result candidate))))
  result)

(defn current-uid-tag
  "Return the numeric UID string of the current process to isolate `/tmp` paths under `fs.protected_regular = 2`."
  []
  (def id-bin (which "id"))
  (if id-bin
    (do
      (def r (run-proc [id-bin "-u"]))
      (if (= (get r :exit-code) 0)
        (string/trim (get r :stdout))
        (or (os/getenv "USER") "0")))
    (or (os/getenv "USER") "0")))

(defn unique-tmp-tag
  "Return a UID-qualified random hex tag safe for multi-user `/tmp` under `fs.protected_regular = 2`."
  []
  (def rb (os/cryptorand 6))
  (def hex @"")
  (each b rb
    (buffer/push-string hex (string/format "%02x" b)))
  (string (current-uid-tag) "-" (string hex)))

(defn nix-store-args
  "Return extra `--store` args when `/nix/store` is absent or unwritable (e.g. inside Antigravity's read-only sandbox)."
  []
  (if-let [custom-store (os/getenv "KIKKO_NIX_STORE")]
    @["--store" custom-store]
    (if (dir-exists? "/nix/store")
      @[]
      (let [uid-str (current-uid-tag)
            shared-store "/tmp/kikko-nix-store"
            st (os/stat shared-store)]
        (if (and st (= (get st :mode) :directory)
                 (= (string (get st :uid)) uid-str)
                 (dir-exists? "/tmp/kikko-nix-store/nix/store"))
          @["--store" shared-store]
          @["--store" (string "/tmp/kikko-nix-store-" uid-str)])))))

(def- ignored-dirs
  {".git" true
   ".worktrees" true
   "node_modules" true
   "result" true})

(defn walk-files
  "Recursively collect relative file paths under `root-dir` matching optional predicate `pred`."
  [root-dir &opt pred]
  (def results @[])
  (defn rec [rel-prefix]
    (def abs-dir (if (= rel-prefix "") root-dir (path-join root-dir rel-prefix)))
    (def entries (sort (os/dir abs-dir)))
    (each name entries
      (def rel (if (= rel-prefix "") name (string rel-prefix "/" name)))
      (def abs (path-join root-dir rel))
      (def st (os/lstat abs))
      (when st
        (case (get st :mode)
          :directory
          (when (and (not (get ignored-dirs name))
                     (not (string/has-prefix? "result-" name)))
            (rec rel))
          :file
          (when (or (nil? pred) (pred rel abs))
            (array/push results rel))))))
  (rec "")
  results)

(defn fnv1a-hex
  "Deterministic double-polynomial hex digest using exact 53-bit integer modulo (no 32-bit bitwise overflow)."
  [s]
  (var h1 290825797)
  (var h2 16777619)
  (each b s
    (set h1 (mod (+ (* h1 131) b) 1000000007))
    (set h2 (mod (+ (* h2 65599) b 31) 1000000009)))
  (string/format "%08x%08x" h1 h2))

(defn worktree-state
  "Inspect Git HEAD, dirty porcelain entries, staged diff, and a deterministic digest of the working tree."
  [repo-root]
  (def head-res (run-proc ["git" "-c" "safe.directory=*" "rev-parse" "HEAD"] :cwd repo-root))
  (def head-sha
    (if (= (get head-res :exit-code) 0)
      (string/trim (get head-res :stdout))
      "no-head"))
  (def status-res (run-proc ["git" "-c" "safe.directory=*" "status" "--porcelain=v1" "-z" "-uall"] :cwd repo-root))
  (def git-ok? (= (get status-res :exit-code) 0))
  (def raw-porcelain
    (if git-ok?
      (get status-res :stdout)
      ""))
  (def cached-res (run-proc ["git" "-c" "safe.directory=*" "diff" "--cached"] :cwd repo-root))
  (def cached-diff
    (if (= (get cached-res :exit-code) 0)
      (get cached-res :stdout)
      ""))
  # Fail closed when `git status` fails so hooks never treat an unreadable repo as clean.
  (def dirty? (or (not git-ok?) (not= raw-porcelain "")))
  (def hash-buf @"")
  (buffer/push-string hash-buf "HEAD:" head-sha "\nGITOK:" (if git-ok? "1" "0") "\nSTATUS:\n" raw-porcelain "\nCACHED:\n" cached-diff "\n")
  (def porcelain-lines @[])
  (when (and git-ok? dirty?)
    (def entries (string/split "\0" raw-porcelain))
    (var idx 0)
    (while (< idx (length entries))
      (def entry (get entries idx))
      (++ idx)
      (when (>= (length entry) 4)
        (def x (get entry 0))
        (def y (get entry 1))
        (def rel (string/slice entry 3))
        (array/push porcelain-lines entry)
        # In `--porcelain=v1 -z`, renames/copies emit a second NUL-terminated orig-path entry
        (when (or (= x (chr "R")) (= x (chr "C")) (= y (chr "R")) (= y (chr "C")))
          (++ idx))
        (def abs (path-join repo-root rel))
        (when (file-exists? abs)
          (buffer/push-string hash-buf "FILE:" rel "\n")
          (buffer/push-string hash-buf (slurp abs))
          (buffer/push-string hash-buf "\nENDFILE\n")))))
  (def sha-bin (which "sha256sum"))
  (def digest
    (if (not git-ok?)
      "git-status-error"
      (if sha-bin
        (do
          (def r (run-proc [sha-bin] :stdin-str (string hash-buf)))
          (if (= (get r :exit-code) 0)
            (first (string/split " " (string/trim (get r :stdout))))
            (fnv1a-hex (string hash-buf))))
        (fnv1a-hex (string hash-buf)))))
  {:head head-sha
   :git-ok git-ok?
   :porcelain (string/join porcelain-lines "\n")
   :dirty dirty?
   :digest digest})

(defn stamp-file-path
  [repo-root]
  (string "/tmp/kikko-verify-stamp-" (current-uid-tag) "-" (fnv1a-hex (os/realpath repo-root)) ".json"))

(defn write-verify-stamp
  "Record that `janet scripts/verify.janet` passed for the exact current worktree digest."
  [repo-root state]
  (def payload
    {:repoRoot (os/realpath repo-root)
     :head (get state :head)
     :digest (get state :digest)
     :dirty (get state :dirty)
     :timestamp (os/time)})
  (spit (stamp-file-path repo-root) (json/encode payload)))

(defn read-verify-stamp
  "Read the last passing verification stamp for `repo-root`, or nil if missing/corrupt."
  [repo-root]
  (def p (stamp-file-path repo-root))
  (if (file-exists? p)
    (try
      (json/decode (slurp p))
      ([_] nil))
    nil))
