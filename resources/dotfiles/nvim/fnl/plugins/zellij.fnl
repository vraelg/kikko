;; Neovim integration for native Zellij 0.44+ zellij-send-keys (pane picker & stdin dispatch)
(local M {})

(fn trim-trailing [s]
  (if (= s nil) "" (string.gsub s "[\r\n]+$" "")))

(fn notify-err [msg]
  (vim.notify (.. "zellij-send-keys: " (trim-trailing msg)) vim.log.levels.ERROR))

(fn M.send_text [text send-enter]
  (if (= (vim.fn.executable "zellij-send-keys") 0)
      (notify-err "executable 'zellij-send-keys' not found in PATH")
      (when (and (not= text nil) (not= text ""))
        (local enter-flag (if (= send-enter false) "--no-enter" "--enter"))
        (local out (vim.fn.system ["zellij-send-keys" "send" "--stdin" enter-flag] text))
        (when (not= vim.v.shell_error 0)
          (notify-err out)))))

(fn M.send_line []
  (M.send_text (vim.api.nvim_get_current_line) true))

(fn M.send_buffer []
  (local lines (vim.api.nvim_buf_get_lines 0 0 -1 false))
  (M.send_text (table.concat lines "\n") true))

(fn M.send_range [line1 line2]
  (local lines (vim.api.nvim_buf_get_lines 0 (- line1 1) line2 false))
  (M.send_text (table.concat lines "\n") true))

(fn M.send_visual []
  (local mode (vim.fn.mode))
  (local lines
    (if (not= vim.fn.getregion nil)
        (vim.fn.getregion (vim.fn.getpos "v") (vim.fn.getpos ".") {:type mode})
        (let [l1 (. (vim.fn.getpos "v") 2)
              l2 (. (vim.fn.getpos ".") 2)
              lo (math.min l1 l2)
              hi (math.max l1 l2)]
          (vim.api.nvim_buf_get_lines 0 (- lo 1) hi false))))
  (local esc (vim.api.nvim_replace_termcodes "<Esc>" true false true))
  (vim.api.nvim_feedkeys esc "nx" false)
  (M.send_text (table.concat lines "\n") true))

(fn M.send_prompt [initial]
  (if (and (not= initial nil) (not= initial ""))
      (M.send_text initial true)
      (vim.ui.input {:prompt "zellij send // "}
        (fn [input]
          (when (and (not= input nil) (not= input ""))
            (M.send_text input true))))))

(fn M.set_target [spec]
  (local args
    (if (= spec "--clear")
        ["zellij-send-keys" "target" "--clear"]
        ["zellij-send-keys" "target" (tostring spec)]))
  (local out (vim.fn.system args))
  (if (not= vim.v.shell_error 0)
      (notify-err out)
      (vim.notify (.. "zellij-send-keys: " (trim-trailing out)) vim.log.levels.INFO)))

(fn M.select_pane [arg]
  (if (and (not= arg nil) (not= arg ""))
      (M.set_target arg)
      (let [raw (vim.fn.system ["zellij-send-keys" "list" "--json"])]
        (if (not= vim.v.shell_error 0)
            (notify-err raw)
            (let [(ok panes) (pcall vim.json.decode raw)]
              (if (or (not ok) (not= (type panes) "table") (= (length panes) 0))
                  (notify-err "no terminal panes available in active Zellij session")
                  (vim.ui.select panes
                    {:prompt "Zellij target pane // "
                     :format_item (fn [item]
                                    (local raw-title (or item.title item.name))
                                    (local title (if (and (not= raw-title nil) (not= raw-title ""))
                                                     raw-title
                                                     "(unnamed)"))
                                    (local focus-tag (if item.is_focused " [focused]" ""))
                                    (string.format "[%s] %s%s" (tostring (or item.pane_id item.id)) title focus-tag))}
                    (fn [choice]
                      (when (not= choice nil)
                        (M.set_target (tostring (or choice.pane_id choice.id))))))))))))

(fn M.list_panes []
  (local out (vim.fn.system ["zellij-send-keys" "list" "--compact"]))
  (if (not= vim.v.shell_error 0)
      (notify-err out)
      (vim.notify (.. "Zellij panes: " (trim-trailing out)) vim.log.levels.INFO)))

(fn M.pick_pane []
  (local out (vim.fn.system ["zellij-send-keys" "pick" "--floating"]))
  (when (not= vim.v.shell_error 0)
    (notify-err out)))

(vim.api.nvim_create_user_command "ZellijSendLine"
  (fn [] (M.send_line))
  {:desc "Send current line to target Zellij pane"})

(vim.api.nvim_create_user_command "ZellijSendSelection"
  (fn [opts] (M.send_range opts.line1 opts.line2))
  {:range true :desc "Send line range to target Zellij pane"})

(vim.api.nvim_create_user_command "ZellijSendBuffer"
  (fn [] (M.send_buffer))
  {:desc "Send entire buffer to target Zellij pane"})

(vim.api.nvim_create_user_command "ZellijSendPrompt"
  (fn [opts] (M.send_prompt opts.args))
  {:nargs "*" :desc "Prompt for command and send to target Zellij pane"})

(vim.api.nvim_create_user_command "ZellijSelectPane"
  (fn [opts] (M.select_pane opts.args))
  {:nargs "?" :desc "Select or set sticky target Zellij pane"})

(vim.api.nvim_create_user_command "ZellijListPanes"
  (fn [] (M.list_panes))
  {:desc "List active Zellij terminal panes"})

(vim.api.nvim_create_user_command "ZellijPickPane"
  (fn [] (M.pick_pane))
  {:desc "Open floating fzf target-pane selector inside Zellij"})

M
