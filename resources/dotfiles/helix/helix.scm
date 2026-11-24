;;; ~/.config/helix/helix.scm
;;; Kikko Steel module loaded first by Helix (`mattwparas/helix` `steel-event-system`).
;;; Every function exported via `(provide ...)` becomes an interactive `:typable-command` in Helix.

(require "helix/editor.scm")
(require "helix/misc.scm")
(require (only-in "helix/components.scm" prompt push-component!))
(require (prefix-in helix. "helix/commands.scm"))
(require (prefix-in helix.static. "helix/static.scm"))
(require-builtin helix/core/text as text.)
(require "run-command/run-command.scm")
(require "repl-ui.hx/coords.scm")

;; 1. Interactive nREPL client (`nrepl.hx` — Clojure, ClojureScript, Janet, Guile, Steel, Elixir, Erlang, Python)
(require "nrepl.hx/nrepl.scm")

;; 2. Tree-sitter structural S-expression editing (`paredit.hx` — Clojure, Janet, Fennel, Scheme, Common Lisp)
(require "paredit.hx/paredit.scm")

;; 3. Declarative Steel plugin manager (`smith.hx`)
(require "smith.hx/smith.scm")

;; 4. Optional Vim modal motions & textobjects (`vim.hx`)
(require "vim-hx/init.scm")

;; 5. Automatic external file-change reloader (`helix-file-watcher`)
(require "helix-file-watcher/file-watcher.scm")

;; 6. Project tree explorer sidebar (`grove.hx`)
(require "grove/grove.scm")

;; 7. Code screenshot generator & interactive menu (`codesnap.hx`)
(require "codesnap/codesnap.scm")
(require "codesnap/codesnap-menu.scm")

;; 8. Seamless Helix <-> Tmux directional pane navigator (`hx-tmux-navigator`)
(require (prefix-in navigator. "hx-tmux-navigator/navigator.scm"))

;; 9. Live Tree-sitter scope context in statusline (`context.hx`, including Clojure/Janet/Fennel `.tsq`)
(require "context/context.scm")

;; 10. Interactive symbol & scope breadcrumbs popup (`breadcrumbs.hx`)
(require "breadcrumbs/breadcrumbs.scm")

;; 11. Interactive project search-and-replace UI (`scooter.hx`)
(require "scooter/scooter.scm")

;; 12. Animated half-page & full-page scrolling (`smooth-scroll.hx`)
(require "smooth-scroll/smooth-scroll.scm")

;; 13. Centered text column, split zoom & Zen mode (`matte.hx`)
(require "matte.hx/matte.scm")

;; 14. Tree-sitter sibling selection extension (`extend-sibling.hx`)
(require "extend-sibling.hx/extend-sibling.scm")

;; 15. 2D character-label jump & selection extension (`flash.hx`)
(require "flash.hx/flash.scm")

;;@doc
;; Move focus to the Helix split on the left, or to the left Tmux pane at the edge.
(define (tmux-move-left)
  (navigator.move-left))

;;@doc
;; Move focus to the Helix split on the right, or to the right Tmux pane at the edge.
(define (tmux-move-right)
  (navigator.move-right))

;;@doc
;; Move focus to the Helix split below, or to the lower Tmux pane at the edge.
(define (tmux-move-down)
  (navigator.move-down))

;;@doc
;; Move focus to the Helix split above, or to the upper Tmux pane at the edge.
(define (tmux-move-up)
  (navigator.move-up))

;;@doc
;; Format the entire current Lisp buffer through `parinfer-rust --mode smart`.
(define (parinfer-smart)
  (helix.static.select_all)
  (helix.pipe "parinfer-rust --mode smart")
  (helix.static.collapse_selection))

;;@doc
;; Open `~/.config/helix/helix.scm` in the current buffer view.
(define (open-helix-scm)
  (helix.open (helix.static.get-helix-scm-path)))

;;@doc
;; Open `~/.config/helix/init.scm` in the current buffer view.
(define (open-init-scm)
  (helix.open (helix.static.get-init-scm-path)))

;; Strip trailing CR/LF characters from a string without mutating interior newlines.
(define (kikko-strip-eol s)
  (let loop ([cur s])
    (let ([n (string-length cur)])
      (if (= n 0)
        cur
        (let ([tail (substring cur (- n 1) n)])
          (if (or (equal? tail "\n") (equal? tail "\r"))
            (loop (substring cur 0 (- n 1)))
            cur))))))

;; Dispatch `text` over stdin to `zellij-send-keys send --stdin --enter`.
(define (kikko-zellij-dispatch! text)
  (let ([clean (kikko-strip-eol text)])
    (if (equal? clean "")
      (set-status! "zellij-send-keys: nothing to send")
      (let ([res (run-argv "zellij-send-keys"
                           (list "send" "--stdin" "--enter")
                           (hash 'stdin clean 'timeout-ms 4000))])
        (if (hash-ref res 'ok)
          (set-status! "zellij-send-keys: dispatched to target pane")
          (set-error! (kikko-strip-eol (hash-ref res 'stderr))))))))

;;@doc
;; Send the active Helix selection to the target Zellij pane (`zellij-send-keys`).
(define (zellij-send-selection)
  (let ([sel (helix.static.current-highlighted-text!)])
    (if (not sel)
      (set-status! "zellij-send-keys: no active selection")
      (kikko-zellij-dispatch! sel))))

;;@doc
;; Send the current cursor line to the target Zellij pane without altering cursor or selection.
(define (zellij-send-line)
  (let* ([focus (editor-focus)]
         [doc-id (editor->doc-id focus)]
         [rope (editor->text doc-id)]
         [sel-obj (helix.static.current-selection-object)]
         [ranges (helix.static.selection->ranges sel-obj)]
         [primary (car ranges)]
         [cursor-pos (helix.static.range->from primary)]
         [line-idx (- (car (char-offset->line-col rope cursor-pos)) 1)]
         [line-str (text.rope->string (text.rope->line rope line-idx))])
    (kikko-zellij-dispatch! line-str)))

;;@doc
;; Send the entire focused Helix buffer to the target Zellij pane.
(define (zellij-send-buffer)
  (let* ([focus (editor-focus)]
         [doc-id (editor->doc-id focus)]
         [buf-str (text.rope->string (editor->text doc-id))])
    (kikko-zellij-dispatch! buf-str)))

;;@doc
;; Prompt for an arbitrary command string and send it to the target Zellij pane.
(define (zellij-send-prompt)
  (push-component!
    (prompt "zellij send // "
      (lambda (cmd)
        (kikko-zellij-dispatch! cmd)))))

;;@doc
;; Set (or clear when empty) the sticky target Zellij pane ID or title for this session.
(define (zellij-target-pane)
  (push-component!
    (prompt "zellij target pane (id/name, empty to clear) // "
      (lambda (raw)
        (let* ([spec (trim raw)]
               [args (if (equal? spec "")
                       (list "target" "--clear")
                       (list "target" spec))]
               [res (run-argv "zellij-send-keys" args (hash 'timeout-ms 4000))])
          (if (hash-ref res 'ok)
            (set-status! (string-append "zellij-send-keys: " (kikko-strip-eol (hash-ref res 'stdout))))
            (set-error! (kikko-strip-eol (hash-ref res 'stderr)))))))))

;;@doc
;; Display active Zellij terminal panes and sticky target status in the Helix statusline.
(define (zellij-list-panes)
  (let ([res (run-argv "zellij-send-keys" (list "list" "--compact") (hash 'timeout-ms 4000))])
    (if (hash-ref res 'ok)
      (set-status! (string-append "Zellij panes: " (kikko-strip-eol (hash-ref res 'stdout))))
      (set-error! (kikko-strip-eol (hash-ref res 'stderr))))))

;;@doc
;; Open the monochrome floating `fzf` target-pane selector inside Zellij.
(define (zellij-pick-pane)
  (let ([res (run-argv "zellij-send-keys" (list "pick" "--floating") (hash 'timeout-ms 4000))])
    (unless (hash-ref res 'ok)
      (set-error! (kikko-strip-eol (hash-ref res 'stderr))))))

(provide
  ;; Kikko helpers, Tmux navigation & Zellij send-keys commands
  tmux-move-left
  tmux-move-right
  tmux-move-down
  tmux-move-up
  parinfer-smart
  open-helix-scm
  open-init-scm
  zellij-send-selection
  zellij-send-line
  zellij-send-buffer
  zellij-send-prompt
  zellij-target-pane
  zellij-list-panes
  zellij-pick-pane

  ;; nrepl.hx
  nrepl-connect
  nrepl-disconnect
  nrepl-jack-in
  nrepl-jack-out
  nrepl-set-timeout
  nrepl-set-orientation
  nrepl-toggle-debug
  nrepl-toggle-auto-load
  nrepl-stats
  nrepl-eval-prompt
  nrepl-eval-selection
  nrepl-eval-buffer
  nrepl-eval-multiple-selections
  nrepl-load-file
  nrepl-interrupt
  nrepl-stdin
  nrepl-lookup
  nrepl-describe
  nrepl-sessions
  nrepl-copy-jack-in-command
  nrepl-shadow-select
  nrepl-cljs-node
  nrepl-cljs-browser
  nrepl-cljs-quit

  ;; paredit.hx
  paredit-inspect
  paredit-print-tree
  paredit-inspect-pairs
  set-paredit-cursor-behaviour!
  barf-backward
  barf-forward
  drag-element-backward
  drag-element-forward
  drag-form-backward
  drag-form-forward
  drag-pair-backward
  drag-pair-forward
  paredit-join
  paredit-split
  raise-element
  raise-form
  slurp-backward
  slurp-forward
  splice-form

  ;; smith.hx
  smith-list
  smith-install
  smith-update
  smith-remove
  smith-enable
  smith-disable
  smith-lock
  smith-restore
  smith-prune
  smith-init
  smith-self-update

  ;; vim.hx
  set-vim-keybindings!
  vim-change-selection
  vim-change-line
  vim-change-word
  vim-change-long-word
  vim-change-prev-word
  vim-change-prev-long-word
  vim-change-word-end
  vim-change-long-word-end
  vim-change-line-end
  vim-change-line-start
  vim-delete-selection
  vim-delete-line
  vim-delete-word
  vim-delete-word-end
  vim-delete-long-word-end
  vim-delete-long-word
  vim-delete-line-end
  vim-delete-line-start
  vim-undo
  vim-append-mode
  visual-line-mode
  exit-visual-line-mode
  vim-exit-insert-mode
  vim-yank-selection
  vim-yank-line

  ;; helix-file-watcher
  spawn-watcher

  ;; grove.hx
  grove-theme
  grove-start!
  grove-focus!
  grove-visibility-toggle!

  ;; codesnap.hx
  codesnap
  codesnap-copy
  codesnap-save
  codesnap-menu
  codesnap-doctor
  codesnap-configure!
  codesnap-reset
  codesnap-export
  codesnap-open-last

  ;; context.hx & breadcrumbs.hx
  context-status-element
  context-enable
  breadcrumbs

  ;; scooter.hx
  scooter
  scooter-new

  ;; smooth-scroll.hx
  half-page-up-smooth
  half-page-down-smooth
  page-up-smooth
  page-down-smooth

  ;; matte.hx
  matte
  matte_widen
  matte_narrow
  zoom
  zen
  matte-width!
  matte-padding!
  matte-soft-wrap!
  matte-bufferline!
  matte-gutter-compensation!

  ;; extend-sibling.hx
  extend_next_sibling
  extend_prev_sibling

  ;; flash.hx
  flash
  flash-backward
  flash-forward
  flash-extend
  flash-extend-backward
  flash-extend-forward)
