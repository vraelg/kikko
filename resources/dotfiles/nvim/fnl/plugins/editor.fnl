;; Structural Treesitter, Smart-Splits v3, Breadcrumbs, Cutlass, Quickfix, Stickybuf, Refactoring & Git UI

;; 0. Smart-Splits.nvim v3 (with separate `smart-splits-backend-tmux` & `smart-splits-backend-zellij-lua` backends)
(local (ok-ss-tmux ss-tmux) (pcall require :smart-splits-backend-tmux))
(when (and ok-ss-tmux (. ss-tmux :setup))
  (ss-tmux.setup {}))

(local (ok-ss-zellij ss-zellij) (pcall require :smart-splits-backend-zellij-lua))
(when (and ok-ss-zellij (. ss-zellij :setup))
  (ss-zellij.setup {:move_cursor {:pane_or_tab false}}))

(local (ok-ss smart-splits) (pcall require :smart-splits))
(when ok-ss
  (local in-zellij (and (not= vim.env.ZELLIJ nil) (not= vim.env.ZELLIJ "")))
  (local in-tmux   (and (not= vim.env.TMUX nil)   (not= vim.env.TMUX "")))
  (local mux-backend
    (if in-zellij "smart-splits-backend-zellij-lua"
        in-tmux   "smart-splits-backend-tmux"
        nil))
  (smart-splits.setup
    {:ignored_buftypes ["nofile" "quickfix" "prompt"]
     :ignored_filetypes ["NvimTree"]
     :default_amount 3
     :at_edge "wrap"
     :float_win_behavior "previous"
     :move_cursor_same_row false
     ;; v3 modular backend specification (tmux vs. zellij)
     :mux {:backend mux-backend}}))

;; 1. Nvim-Treesitter & Nvim-Treesitter-Context (gated on `lsp.treesitter`)
(when (not= vim.g.kikko_treesitter_enabled false)
  (local (ok-ts ts-configs) (pcall require :nvim-treesitter.configs))
  (if ok-ts
      (ts-configs.setup
        {:highlight {:enable true
                     :additional_vim_regex_highlighting false}
         :indent {:enable true}})
      ;; Neovim 0.11+ native Treesitter highlighting + indentation (nvim-treesitter `main` branch drops `.configs`)
      (do
        (local ts-augroup (vim.api.nvim_create_augroup "KikkoNativeTreesitter" {:clear true}))
        (vim.api.nvim_create_autocmd "FileType"
          {:group ts-augroup
           :callback (fn [ev]
                       (when (pcall vim.treesitter.start ev.buf)
                         (local (ok-nts nts) (pcall require :nvim-treesitter))
                         (when (and ok-nts (= (type (. nts :indentexpr)) :function))
                           (tset (. vim.bo ev.buf) :indentexpr "v:lua.require'nvim-treesitter'.indentexpr()"))))})))

  (local (ok-tsc ts-context) (pcall require :treesitter-context))
  (when ok-tsc
    (ts-context.setup
      {:enable true
       :max_lines 3
       :min_window_height 20
       :line_numbers true
       :multiline_threshold 1
       :trim_scope "outer"
       :mode "cursor"
       :separator "─"})))

;; 2. Dropbar.nvim: Polymorphic LSP + Treesitter Winbar Breadcrumbs (Strict ASCII)
(local (ok-dropbar dropbar) (pcall require :dropbar))
(when ok-dropbar
  (dropbar.setup
    {:icons {:enable true
             :ui {:bar {:separator " > " :extends "..."}
                  :menu {:separator " " :indicator "▸"}}
             :kinds {:symbols {:File "[fl] " :Module "[md] " :Namespace "[ns] "
                               :Package "[pk] " :Class "[cl] " :Method "[mt] "
                               :Property "[pr] " :Field "[fd] " :Constructor "[ct] "
                               :Enum "[en] " :Interface "[if] " :Function "[fn] "
                               :Variable "[vr] " :Constant "[cn] " :String "[st] "
                               :Number "[nm] " :Boolean "[bl] " :Array "[ar] "
                               :Object "[ob] " :Keyword "[kw] " :Null "[nl] "
                               :EnumMember "[em] " :Struct "[st] " :Event "[ev] "
                               :Operator "[op] " :TypeParameter "[tp] "}}}
     :menu {:win_configs {:border "single"}}})
  (local (ok-db-api dropbar-api) (pcall require :dropbar.api))
  (when ok-db-api
    (vim.keymap.set :n "<leader>;" dropbar-api.pick
      {:silent true :desc "Dropbar: Interactive breadcrumb picker"})))

;; 2b. Fzf-Lua (fuzzy files/grep/buffers) & Oil.nvim (buffer-native file explorer)
(local (ok-fzf fzf-lua) (pcall require :fzf-lua))
(when ok-fzf
  (fzf-lua.setup
    {:winopts {:border "single"
               :preview {:border "single" :layout "horizontal"}}
     :fzf_opts {:--layout "reverse" :--info "inline-right"}
     :files {:fd_opts "--color=never --type f --hidden --follow --exclude .git"}
     :grep {:rg_opts "--column --line-number --no-heading --color=never --smart-case --max-columns=4096 -e"}}))

(local (ok-oil oil) (pcall require :oil))
(when ok-oil
  (oil.setup
    {:default_file_explorer true
     :columns ["permissions" "size" "mtime"]
     :view_options {:show_hidden true}
     :float {:border "single"}}))

;; 3. Cutlass.nvim: Strictly opt-in (`vim.g.kikko_enable_cutlass = true` in `~/.config/nvim-local/init.lua`)
;; Preserves native Vim `m` marks by default.
(when (= vim.g.kikko_enable_cutlass true)
  (local (ok-cutlass cutlass) (pcall require :cutlass))
  (when ok-cutlass
    (cutlass.setup
      {:cut_key "m"
       :override_del true
       :exclude []
       :registers {:select "_"
                   :delete "_"
                   :change "_"}})))

;; 4. Nvim-Bqf: Enhanced Quickfix Window with Treesitter Preview & fzf
(local (ok-bqf bqf) (pcall require :bqf))
(when ok-bqf
  (bqf.setup
    {:auto_enable true
     :magic_window true
     :auto_resize_height true
     :preview {:border "single"
               :winblend 0
               :win_height 15
               :win_vheight 15
               :show_title true
               :should_preview_cb (fn [bufnr _qwinid]
                                    (local bufname (vim.api.nvim_buf_get_name bufnr))
                                    (local fsize (vim.fn.getfsize bufname))
                                    (< fsize (* 100 1024)))}}))

;; 5. Stickybuf.nvim: Pin special splits (:GeminiToggle, :AnteToggle, :KwtSwitch, Conjure log, quickfix, Neogit)
(local (ok-sticky stickybuf) (pcall require :stickybuf))
(when ok-sticky
  (stickybuf.setup
    {:get_auto_pin (fn [bufnr]
                     (local buftype (. vim.bo bufnr :buftype))
                     (local filetype (. vim.bo bufnr :filetype))
                     (local bufname (vim.api.nvim_buf_get_name bufnr))
                     (if (or (= buftype "terminal")
                             (= filetype "qf")
                             (= filetype "NeogitStatus")
                             (= filetype "DiffviewFiles")
                             (= filetype "trouble")
                             (not= (string.find bufname "conjure%-log%-") nil))
                         "buftype"
                         (stickybuf.should_auto_pin bufnr)))}))

;; 6. Debugprint.nvim & Textobj-Diagnostic.nvim
(local (ok-dp debugprint) (pcall require :debugprint))
(when ok-dp
  (debugprint.setup
    {:print_tag "DEBUGPRINT"
     :display_counter true
     :display_snippet true}))

(local (ok-td textobj-diag) (pcall require :textobj-diagnostic))
(when ok-td
  (textobj-diag.setup {:create_default_keymaps true}))

;; 7. Marks.nvim: Sign-column marks visualization & navigation under <leader>m (preserving 'm' for cutlass.nvim)
(local (ok-marks marks) (pcall require :marks))
(when ok-marks
  (marks.setup
    {:default_mappings false
     :mappings {:set "<leader>mm"
                :set_next "<leader>m,"
                :toggle "<leader>m;"
                :next "<leader>m]"
                :prev "<leader>m["
                :preview "<leader>m:"
                :delete "<leader>mx"
                :delete_line "<leader>md"
                :delete_buf "<leader>mD"}
     :cyclic true
     :force_write_shada false
     :refresh_interval 250
     :sign_priority {:lower 10 :upper 15 :builtin 8 :bookmark 20}}))

;; 8. Refactoring.nvim: Treesitter AST Extract & Inline Operations
(local (ok-ref refactoring) (pcall require :refactoring))
(when ok-ref
  (refactoring.setup
    {:prompt_func_return_type {:go true :cpp true :c true :java true :rust true}
     :prompt_func_param_type  {:go true :cpp true :c true :java true :rust true}}))

;; 9. Trouble.nvim: Structured Diagnostics, Symbols & Quickfix Drawer (Monochrome ASCII)
(local (ok-trouble trouble) (pcall require :trouble))
(when ok-trouble
  (trouble.setup
    {:auto_close false
     :auto_preview true
     :focus true
     :icons {:indent {:top "│ " :middle "├─" :last "└─" :fold_open "▾ " :fold_closed "▸ " :ws "  "}
             :folder_closed "[+] "
             :folder_open   "[-] "
             :kinds {:Array "[ar] " :Boolean "[bl] " :Class "[cl] " :Constant "[cn] "
                     :Constructor "[ct] " :Enum "[en] " :EnumMember "[em] " :Event "[ev] "
                     :Field "[fd] " :File "[fl] " :Function "[fn] " :Interface "[if] "
                     :Key "[ky] " :Method "[mt] " :Module "[md] " :Namespace "[ns] "
                     :Null "[nl] " :Number "[nm] " :Object "[ob] " :Operator "[op] "
                     :Package "[pk] " :Property "[pr] " :String "[st] " :Struct "[st] "
                     :TypeParameter "[tp] " :Variable "[vr] "}}}))

;; 10. Which-Key.nvim: Monochrome Single-Border Keymap Discovery Popup
(local (ok-wk which-key) (pcall require :which-key))
(when ok-wk
  (which-key.setup
    {:preset "helix"
     :delay 350
     :win {:border "single"}
     :icons {:mappings false
             :breadcrumb ">"
             :separator "->"
             :group "+"
             :ellipsis "..."}})
  (pcall which-key.add
    [{1 "<leader><leader>" :group "Swap Split Buffer"}
     {1 "<leader>a" :group "AI Agent (Gemini / Ante)"}
     {1 "<leader>c" :group "CodeLens / Code Action"}
     {1 "<leader>d" :group "Debugprint"}
     {1 "<leader>e" :group "Oil File Explorer"}
     {1 "<leader>f" :group "Find / Live Grep (fzf-lua)"}
     {1 "<leader>g" :group "Git (Neogit / Diffview)"}
     {1 "<leader>h" :group "Git Hunks / Herdr"}
     {1 "<leader>i" :group "Inlay Hints"}
     {1 "<leader>k" :group "kwt Worktrees"}
     {1 "<leader>l" :group "LSP Format"}
     {1 "<leader>m" :group "Marks"}
     {1 "<leader>r" :group "Refactor / Rename"}
     {1 "<leader>s" :group "Symbols (Namu)"}
     {1 "<leader>x" :group "Trouble / Diagnostics"}
     {1 "<leader>z" :group "Zellij Send-Keys"}
     {1 "<localleader>c" :group "Conjure: Client / Connect"}
     {1 "<localleader>e" :group "Conjure: Evaluate Form"}
     {1 "<localleader>g" :group "Conjure: Goto Definition"}
     {1 "<localleader>l" :group "Conjure: REPL Log / HUD"}
     {1 "<localleader>r" :group "Conjure: Refresh / Reset"}
     {1 "<localleader>s" :group "Conjure: REPL Session"}
     {1 "<localleader>t" :group "Conjure: Run Tests"}
     {1 "<localleader>v" :group "Conjure: View Value"}]))

;; 11. Gitsigns.nvim & Diffview.nvim: Monochrome Git Gutter & Unified Diff Inspector
(local (ok-gs gitsigns) (pcall require :gitsigns))
(when ok-gs
  (gitsigns.setup
    {:signs {:add          {:text "│"}
             :change       {:text "│"}
             :delete       {:text "▁"}
             :topdelete    {:text "‾"}
             :changedelete {:text "~"}
             :untracked    {:text "┆"}}
     :preview_config {:border "single"}
     :on_attach (fn [bufnr]
                  (local gs package.loaded.gitsigns)
                  (local map (fn [mode l r desc]
                               (vim.keymap.set mode l r {:buffer bufnr :silent true :desc desc})))
                  (map :n "]h" (fn [] (gs.nav_hunk :next)) "Git: Next hunk")
                  (map :n "[h" (fn [] (gs.nav_hunk :prev)) "Git: Previous hunk")
                  (map :n "<leader>hs" gs.stage_hunk "Git: Stage hunk")
                  (map :n "<leader>hr" gs.reset_hunk "Git: Reset hunk")
                  (map :n "<leader>hp" gs.preview_hunk "Git: Preview hunk")
                  (map :n "<leader>hb" (fn [] (gs.blame_line {:full true})) "Git: Blame line"))}))

(local (ok-dv diffview) (pcall require :diffview))
(when ok-dv
  (diffview.setup
    {:use_icons false
     :signs {:fold_closed "▸ " :fold_open "▾ " :done "✓"}}))
