;; Neovim integration for Google Gemini CLI (`gemini-cli`, default), opt-in AntigmaLabs/ante,
;; kenn-io/kwt, and herdrdev/herdr — with stateful single-pane toggles so repeated presses
;; show/hide the live terminal buffer rather than spawning duplicate splits.

(local state {:gemini {:buf nil :win nil}
              :ante   {:buf nil :win nil}})

(fn toggle-agent [key cmd width missing-msg]
  (let [entry (. state key)
        cur-win entry.win
        cur-buf entry.buf]
    (if (and cur-win
             (vim.api.nvim_win_is_valid cur-win)
             cur-buf
             (= (vim.api.nvim_win_get_buf cur-win) cur-buf))
        (do
          (vim.api.nvim_win_hide cur-win)
          (set entry.win nil))
        (if (and cur-buf (vim.api.nvim_buf_is_valid cur-buf))
            (do
              (vim.cmd (.. "botright vsplit | vertical resize " (tostring width)))
              (let [win (vim.api.nvim_get_current_win)]
                (vim.api.nvim_win_set_buf win cur-buf)
                (set entry.win win)
                (vim.cmd "startinsert")))
            (if (= (vim.fn.executable cmd) 1)
                (do
                  (vim.cmd (.. "botright vsplit | vertical resize " (tostring width) " | terminal " cmd))
                  (let [win (vim.api.nvim_get_current_win)
                        buf (vim.api.nvim_get_current_buf)]
                    (set entry.win win)
                    (set entry.buf buf)
                    (tset vim.bo buf :bufhidden "hide")
                    (vim.cmd "startinsert")))
                (vim.notify missing-msg vim.log.levels.WARN))))))

(vim.api.nvim_create_user_command "GeminiToggle"
  (fn []
    (toggle-agent :gemini "gemini" 84
      "gemini-cli is not installed in this VM (enable `ai.gemini = true`)."))
  {:desc "Toggle Google Gemini CLI coding agent in a persistent vertical terminal split"})

(vim.api.nvim_create_user_command "GeminiTerm"
  (fn []
    (if (= (vim.fn.executable "gemini") 1)
        (vim.cmd "botright split | resize 20 | terminal gemini")
        (vim.notify "gemini-cli is not installed in this VM (enable `ai.gemini = true`)." vim.log.levels.WARN)))
  {:desc "Open Google Gemini CLI coding agent in a horizontal split"})

(vim.api.nvim_create_user_command "AnteToggle"
  (fn []
    (toggle-agent :ante "ante" 84
      "ante is opt-in (enable `ai.ante = true` and `system.allowPrebuiltBinaries = true`)."))
  {:desc "Toggle opt-in AntigmaLabs/ante coding agent in a persistent vertical terminal split"})

(vim.api.nvim_create_user_command "AnteTerm"
  (fn []
    (if (= (vim.fn.executable "ante") 1)
        (vim.cmd "botright split | resize 20 | terminal ante")
        (vim.notify "ante is opt-in (enable `ai.ante = true` and `system.allowPrebuiltBinaries = true`)." vim.log.levels.WARN)))
  {:desc "Open opt-in AntigmaLabs/ante coding agent in a horizontal split"})

(vim.api.nvim_create_user_command "KwtSwitch"
  (fn []
    (vim.cmd "botright split | resize 18 | terminal kwt"))
  {:desc "Open kwt Git worktree dashboard"})

(vim.api.nvim_create_user_command "HerdrAttach"
  (fn []
    (vim.cmd "tabnew | terminal herdr"))
  {:desc "Open Herdr agent multiplexer in a new tab"})
