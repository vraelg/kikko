;; Neovim integration for AntigmaLabs/ante, kenn-io/kwt, and herdrdev/herdr
(vim.api.nvim_create_user_command "AnteToggle"
  (fn []
    (vim.cmd "botright vsplit | vertical resize 84 | terminal ante"))
  {:desc "Open AntigmaLabs/ante coding agent in a vertical terminal split"})

(vim.api.nvim_create_user_command "AnteTerm"
  (fn []
    (vim.cmd "botright split | resize 20 | terminal ante"))
  {:desc "Open AntigmaLabs/ante coding agent in a horizontal split (use /term inside)"})

(vim.api.nvim_create_user_command "KwtSwitch"
  (fn []
    (vim.cmd "botright split | resize 18 | terminal kwt"))
  {:desc "Open kwt Git worktree dashboard"})

(vim.api.nvim_create_user_command "HerdrAttach"
  (fn []
    (vim.cmd "tabnew | terminal herdr"))
  {:desc "Open Herdr agent multiplexer in a new tab"})
