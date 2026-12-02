(set vim.g.mapleader " ")
(set vim.g.maplocalleader ",")

(local opts
  {:number         true
   :relativenumber true
   :signcolumn     "yes:1"
   :cursorline     true
   :termguicolors  true
   :expandtab      true
   :shiftwidth     2
   :tabstop        2
   :softtabstop    2
   :smartindent    true
   :ignorecase     true
   :smartcase      true
   :updatetime     150
   :timeoutlen     300
   :splitright     true
   :splitbelow     true
   :scrolloff      6
   :sidescrolloff  8
   :undofile       true
   :swapfile       false
   :backup         false
   :clipboard      "unnamedplus"
   :grepprg        "rg --vimgrep --smart-case"
   :grepformat     "%f:%l:%c:%m"
   :completeopt    "menu,menuone,noselect"
   :shortmess      "filnxtToOFc"
   :fillchars      "eob: ,vert:│,fold:─,diff:╱"
   :list           true
   :listchars      "tab:▸ ,trail:·,nbsp:␣"})

(each [k v (pairs opts)]
  (tset vim.opt k v))

;; Filetype detection for Clojure dialects (Carp/ClojureDart/let-go), F#, Gambit/Scheme, Hare, Hyprland, Janet, Nim, QuickShell QML, Scala, Swift, V & Windows GUI
(vim.filetype.add
  {:extension {:carp     "clojure"
               :cljc     "clojure"
               :cljd     "clojure"
               :cljs     "clojure"
               :fs       "fsharp"
               :fsi      "fsharp"
               :fsx      "fsharp"
               :ha       "hare"
               :hlsl     "hlsl"
               :hlsli    "hlsl"
               :janet    "janet"
               :jdn      "janet"
               :lg       "clojure"
               :manifest "xml"
               :nim      "nim"
               :nims     "nim"
               :nsh      "nsis"
               :nsi      "nsis"
               :qml      "qml"
               :rc       "rc"
               :rc2      "rc"
               :sc       "scala"
               :scm      "scheme"
               :sld      "scheme"
               :swift    "swift"
               :v        "v"
               :vsh      "vsh"
               :vv       "v"
               :wxi      "xml"
               :wxs      "xml"}
   :pattern {".*/hypr/.*%.conf" "hyprlang"
             "hypr.*%.conf"     "hyprlang"
             ".*%.nimble"       "nim"
             "v%.mod"           "v"}})

;; Headless Guest VM Clipboard Bridge:
;; Prefers explicit `kikko-clip` (AF_VSOCK SecBuf bridge matching Host `osc52=disabled` policy),
;; falling back to native Neovim OSC 52 copy+paste when `kikko-clip` is unavailable.
(when (and (= (or vim.env.WAYLAND_DISPLAY "") "")
           (= (or vim.env.DISPLAY "") ""))
  (if (= (vim.fn.executable "kikko-clip") 1)
      (set vim.g.clipboard
        {:name "kikko-clip"
         :copy {:+ ["kikko-clip" "copy"]
                :* ["kikko-clip" "copy"]}
         :paste {:+ ["kikko-clip" "paste"]
                 :* ["kikko-clip" "paste"]}
         :cache_enabled 0})
      (let [(ok-osc52 osc52) (pcall require :vim.ui.clipboard.osc52)]
        (when ok-osc52
          (set vim.g.clipboard
            {:name "OSC 52"
             :copy {:+ (osc52.copy "+")
                    :* (osc52.copy "*")}
             :paste {:+ (osc52.paste "+")
                     :* (osc52.paste "*")}})))))

;; Native last-cursor-position restoration on BufReadPost (replaces ethanholz/nvim-lastplace)
(vim.api.nvim_create_autocmd "BufReadPost"
  {:callback (fn [ev]
               (local exclude {:gitcommit true :gitrebase true :svn true :hgcommit true})
               (local ft (. vim.bo ev.buf :filetype))
               (when (not (. exclude ft))
                 (local mark (vim.api.nvim_buf_get_mark ev.buf "\""))
                 (local lcount (vim.api.nvim_buf_line_count ev.buf))
                 (when (and (> (. mark 1) 0) (<= (. mark 1) lcount))
                   (pcall vim.api.nvim_win_set_cursor 0 mark))))})
