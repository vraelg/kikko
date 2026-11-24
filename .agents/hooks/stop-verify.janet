#!/usr/bin/env janet
# .agents/hooks/stop-verify.janet
# Antigravity Stop hook:
# Enforces "Verify reality" & "Finish the job" from AGENTS.md by preventing an agent
# turn from terminating while uncommitted repository edits lack a matching passing
# verification stamp from `janet scripts/verify.janet`.

(import ../../scripts/lib/common)
(import ../../scripts/lib/json)

(def- max-stop-continuations 3)

(defn- emit-and-exit
  [payload]
  (print (json/encode payload))
  (os/exit 0))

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

  # Only gate normal model turn completion (`NO_TOOL_CALL`).
  # Never block user cancellations, errors, or budget/invocation ceilings.
  (def reason (or (get payload "terminationReason") ""))
  (when (not= reason "NO_TOOL_CALL")
    (emit-and-exit {:decision "allow"}))

  (def repo-root (common/find-repo-root))
  (def wt (common/worktree-state repo-root))

  # Clean working tree requires no uncommitted-change verification
  (when (not (get wt :dirty))
    (emit-and-exit {:decision "allow"}))

  (def conv-id (or (get payload "conversationId") "default"))
  (def retry-file
    (string "/tmp/kikko-stop-retries-" (common/current-uid-tag) "-"
            (common/fnv1a-hex (string conv-id ":" (get wt :digest))) ".txt"))

  # If `janet scripts/verify.janet` already passed for this exact worktree digest, allow stop!
  (def stamp (common/read-verify-stamp repo-root))
  (when (and stamp (= (get stamp "digest") (get wt :digest)))
    (try (os/rm retry-file) ([_] nil))
    (emit-and-exit {:decision "allow"}))

  # Circuit breaker: never trap the user in more than `max-stop-continuations` retries,
  # and never block read-only subagents whose `/tmp` is mounted read-only.
  (def prev-retries
    (if (common/file-exists? retry-file)
      (or (scan-number (string/trim (slurp retry-file))) 0)
      0))
  (when (>= prev-retries max-stop-continuations)
    (try (os/rm retry-file) ([_] nil))
    (emit-and-exit {:decision "allow"}))

  (def wrote-ok
    (try
      (do (spit retry-file (string (+ prev-retries 1))) true)
      ([_] false)))
  (when (not wrote-ok)
    (emit-and-exit {:decision "allow"}))
  (emit-and-exit
    {:decision "continue"
     :reason "Repository contains unverified changes (no passing verification stamp for the current working-tree digest). Per AGENTS.md ('Verify reality'), execute `janet scripts/verify.janet`, inspect its output, and resolve any failures before concluding your turn."}))
