(local map vim.keymap.set)

;; Clear search highlight
(map :n "<Esc>" "<cmd>nohlsearch<CR>" {:silent true})

;; Reselect visual block after indent/outdent (replaces gbprod/stay-in-place.nvim)
(map :v "<" "<gv" {:silent true :desc "Outdent and keep visual selection"})
(map :v ">" ">gv" {:silent true :desc "Indent and keep visual selection"})

;; Linewise auto-indented paste above/below current line
(map :n "[p" "O<Esc>p==" {:silent true :desc "Paste above and re-indent"})
(map :n "]p" "o<Esc>p==" {:silent true :desc "Paste below and re-indent"})

;; Smart-Splits.nvim v3: Seamless navigation, resizing & buffer swapping across Neovim, Tmux & Zellij
(map :n "<C-h>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.move_cursor_left)  (vim.cmd "wincmd h")))) {:silent true :desc "Focus left split/pane"})
(map :n "<C-j>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.move_cursor_down)  (vim.cmd "wincmd j")))) {:silent true :desc "Focus lower split/pane"})
(map :n "<C-k>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.move_cursor_up)    (vim.cmd "wincmd k")))) {:silent true :desc "Focus upper split/pane"})
(map :n "<C-l>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.move_cursor_right) (vim.cmd "wincmd l")))) {:silent true :desc "Focus right split/pane"})
(map :n "<C-\\>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.move_cursor_previous) (vim.cmd "wincmd p")))) {:silent true :desc "Focus previous split/pane"})

(map :n "<M-h>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.resize_left)  (vim.cmd "vertical resize -3")))) {:silent true :desc "Resize split/pane left"})
(map :n "<M-j>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.resize_down)  (vim.cmd "resize +3"))))          {:silent true :desc "Resize split/pane down"})
(map :n "<M-k>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.resize_up)    (vim.cmd "resize -3"))))          {:silent true :desc "Resize split/pane up"})
(map :n "<M-l>" (fn [] (let [(ok ss) (pcall require :smart-splits)] (if ok (ss.resize_right) (vim.cmd "vertical resize +3")))) {:silent true :desc "Resize split/pane right"})

(map :n "<leader><leader>h" (fn [] (let [(ok ss) (pcall require :smart-splits)] (when ok (ss.swap_buf_left))))  {:silent true :desc "Swap buffer left"})
(map :n "<leader><leader>j" (fn [] (let [(ok ss) (pcall require :smart-splits)] (when ok (ss.swap_buf_down))))  {:silent true :desc "Swap buffer down"})
(map :n "<leader><leader>k" (fn [] (let [(ok ss) (pcall require :smart-splits)] (when ok (ss.swap_buf_up))))    {:silent true :desc "Swap buffer up"})
(map :n "<leader><leader>l" (fn [] (let [(ok ss) (pcall require :smart-splits)] (when ok (ss.swap_buf_right)))) {:silent true :desc "Swap buffer right"})

;; File Explorer (Oil.nvim) & Fuzzy Finder (fzf-lua with Ripgrep/BQF fallback)
(map :n "-"          "<cmd>Oil<CR>" {:silent true :desc "Oil: Open parent directory"})
(map :n "<leader>e"  "<cmd>Oil<CR>" {:silent true :desc "Oil: Open file explorer"})

(map :n "<leader>ff"
  (fn []
    (let [(ok fzf) (pcall require :fzf-lua)]
      (if ok (fzf.files) (vim.cmd "find "))))
  {:silent true :desc "Find files (fzf-lua)"})

(map :n "<leader>fb"
  (fn []
    (let [(ok fzf) (pcall require :fzf-lua)]
      (if ok (fzf.buffers) (vim.cmd "buffers"))))
  {:silent true :desc "Find open buffers (fzf-lua)"})

(map :n "<leader>fh"
  (fn []
    (let [(ok fzf) (pcall require :fzf-lua)]
      (if ok (fzf.help_tags) (vim.cmd "help "))))
  {:silent true :desc "Search help tags (fzf-lua)"})

(map :n "<leader>fw"
  (fn []
    (let [(ok fzf) (pcall require :fzf-lua)]
      (if ok
          (fzf.grep_cword)
          (let [word (vim.fn.expand "<cword>")]
            (when (not= word "")
              (vim.cmd (.. "silent grep! " (vim.fn.shellescape word)))
              (vim.cmd "copen"))))))
  {:silent true :desc "Search word under cursor (fzf-lua / BQF)"})

(map :n "<leader>fg"
  (fn []
    (let [(ok fzf) (pcall require :fzf-lua)]
      (if ok
          (fzf.live_grep)
          (let [query (vim.fn.input "rg // ")]
            (when (not= query "")
              (vim.cmd (.. "silent grep! " (vim.fn.shellescape query)))
              (vim.cmd "copen"))))))
  {:silent true :desc "Live ripgrep project search (fzf-lua / BQF)"})

;; Namu.nvim: Fuzzy LSP/Treesitter Symbol, Call-Hierarchy & Diagnostic Navigator
(map :n "<leader>ss" "<cmd>Namu symbols<CR>"       {:silent true :desc "Namu: Jump to buffer symbol"})
(map :n "<leader>sw" "<cmd>Namu workspace<CR>"     {:silent true :desc "Namu: Jump to workspace symbol"})
(map :n "<leader>sd" "<cmd>Namu diagnostics<CR>"   {:silent true :desc "Namu: Jump to diagnostic"})
(map :n "<leader>sc" "<cmd>Namu callhierarchy<CR>" {:silent true :desc "Namu: Inspect call hierarchy"})

;; Goto-Preview: Stackable Floating LSP Previews
(map :n "gpd" (fn [] (let [(ok gp) (pcall require :goto-preview)] (when ok (gp.goto_preview_definition))))       {:silent true :desc "Preview definition in float"})
(map :n "gpt" (fn [] (let [(ok gp) (pcall require :goto-preview)] (when ok (gp.goto_preview_type_definition))))  {:silent true :desc "Preview type definition in float"})
(map :n "gpi" (fn [] (let [(ok gp) (pcall require :goto-preview)] (when ok (gp.goto_preview_implementation))))   {:silent true :desc "Preview implementation in float"})
(map :n "gpD" (fn [] (let [(ok gp) (pcall require :goto-preview)] (when ok (gp.goto_preview_declaration))))      {:silent true :desc "Preview declaration in float"})
(map :n "gpr" (fn [] (let [(ok gp) (pcall require :goto-preview)] (when ok (gp.goto_preview_references))))       {:silent true :desc "Preview references in float"})
(map :n "gP"  (fn [] (let [(ok gp) (pcall require :goto-preview)] (when ok (gp.close_all_win))))                 {:silent true :desc "Close all preview floats"})

;; Trouble.nvim: Structured Diagnostics, Symbols, LSP & Quickfix Lists
(map :n "<leader>xx" "<cmd>Trouble diagnostics toggle<CR>"                        {:silent true :desc "Trouble: Workspace diagnostics"})
(map :n "<leader>xb" "<cmd>Trouble diagnostics toggle filter.buf=0<CR>"           {:silent true :desc "Trouble: Buffer diagnostics"})
(map :n "<leader>xs" "<cmd>Trouble symbols toggle focus=false<CR>"                {:silent true :desc "Trouble: Document symbols"})
(map :n "<leader>xl" "<cmd>Trouble lsp toggle focus=false win.position=right<CR>" {:silent true :desc "Trouble: LSP definitions/references"})
(map :n "<leader>xq" "<cmd>Trouble qflist toggle<CR>"                             {:silent true :desc "Trouble: Quickfix list"})

;; Refactoring.nvim: Treesitter AST Extract & Inline Operations
(map :x "<leader>re" ":Refactor extract "         {:desc "Refactor: Extract function"})
(map :x "<leader>rf" ":Refactor extract_to_file " {:desc "Refactor: Extract function to file"})
(map :x "<leader>rv" ":Refactor extract_var "     {:desc "Refactor: Extract variable"})
(map [:n :x] "<leader>ri" ":Refactor inline_var<CR>" {:silent true :desc "Refactor: Inline variable"})
(map :n "<leader>rb" ":Refactor extract_block<CR>"   {:silent true :desc "Refactor: Extract block"})

;; Debugprint.nvim: Bulk purge all debug print statements in buffer
(map :n "<leader>dp" "<cmd>DeleteDebugPrints<CR>" {:silent true :desc "Delete all debugprint statements"})

;; Git (Neogit, Diffview) & AI Agent Orchestration (Gemini CLI, opt-in Ante, kwt, Herdr)
(map :n "<leader>gg" "<cmd>Neogit<CR>"                {:desc "Open Neogit status"})
(map :n "<leader>gd" "<cmd>DiffviewOpen<CR>"          {:desc "Open Diffview worktree diff"})
(map :n "<leader>gh" "<cmd>DiffviewFileHistory %<CR>" {:desc "Open Diffview file history"})
(map :n "<leader>gX" "<cmd>DiffviewClose<CR>"         {:desc "Close Diffview tab"})
(map :n "<leader>aa" "<cmd>GeminiToggle<CR>"          {:desc "Toggle Gemini CLI AI Agent split"})
(map :n "<leader>at" "<cmd>GeminiTerm<CR>"            {:desc "Open Gemini CLI AI Agent in horizontal split"})
(map :n "<leader>aA" "<cmd>AnteToggle<CR>"            {:desc "Toggle opt-in Ante AI Agent split"})
(map :n "<leader>kw" "<cmd>KwtSwitch<CR>"             {:desc "Switch kwt Git worktree"})
(map :n "<leader>hd" "<cmd>HerdrAttach<CR>"           {:desc "Jump to Herdr agent pane"})

;; Zellij Send-Keys (native Zellij 0.44+ CLI): Send lines, selections, buffers & prompts to panes
(map :n "<leader>zl" "<cmd>ZellijSendLine<CR>"        {:silent true :desc "Zellij: Send current line"})
(map :n "<leader>zs" "<cmd>ZellijSendLine<CR>"        {:silent true :desc "Zellij: Send current line"})
(map :x "<leader>zs" (fn [] (let [(ok z) (pcall require :plugins.zellij)] (when ok (z.send_visual)))) {:silent true :desc "Zellij: Send visual selection"})
(map :n "<leader>zb" "<cmd>ZellijSendBuffer<CR>"      {:silent true :desc "Zellij: Send entire buffer"})
(map :n "<leader>zp" "<cmd>ZellijSendPrompt<CR>"      {:silent true :desc "Zellij: Prompt & send command"})
(map :n "<leader>zt" "<cmd>ZellijSelectPane<CR>"      {:silent true :desc "Zellij: Select target pane"})
(map :n "<leader>zL" "<cmd>ZellijListPanes<CR>"       {:silent true :desc "Zellij: List active panes"})
(map :n "<leader>zf" "<cmd>ZellijPickPane<CR>"        {:silent true :desc "Zellij: Floating fzf target selector"})
