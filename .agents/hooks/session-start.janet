#!/usr/bin/env janet
# .agents/hooks/session-start.janet
# Antigravity SessionStart hook: injects concise Kikko verification context once per session.

(import ../../scripts/lib/json)

(defn main
  [& _args]
  # Consume stdin JSON payload (if any) per Antigravity hook contract
  (file/read stdin :all)
  (print
    (json/encode
      {:injectSteps
       @[{:systemMessage
          {:systemMessage
           "Kikko verification harness active (AGENTS.md): PreToolUse shadow-checks .nix/.janet/.sh/.c edits before disk mutation, and Stop requires `janet scripts/verify.janet` to pass on the exact current worktree before finishing."}}]}))
  (os/exit 0))
