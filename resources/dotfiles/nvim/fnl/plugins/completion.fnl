;; Minimalist monochrome configuration for blink.cmp, colorful-menu.nvim, blink.pairs, and blink.indent
(local (ok-cm colorful-menu) (pcall require :colorful-menu))
(when ok-cm
  (colorful-menu.setup {:max_width 60}))

(local (ok-cmp blink-cmp) (pcall require :blink.cmp))
(when ok-cmp
  (local menu-draw
    (if ok-cm
        {:columns [[:kind] [:label :gap 1]]
         :components {:label {:text      (fn [ctx] (colorful-menu.blink_components_text ctx))
                              :highlight (fn [ctx] (colorful-menu.blink_components_highlight ctx))}}}
        {:columns [[:label :label_description :gap 1]
                   [:kind]]}))
  (blink-cmp.setup
    {:keymap {:preset "default"
              :<C-space> [:show :show_documentation :hide_documentation]
              :<C-e>     [:hide]
              :<CR>      [:accept :fallback]
              :<Tab>     [:select_next :snippet_forward :fallback]
              :<S-Tab>   [:select_prev :snippet_backward :fallback]
              :<C-b>     [:scroll_documentation_up :fallback]
              :<C-f>     [:scroll_documentation_down :fallback]}
     :cmdline {:enabled true
               :keymap {:preset "cmdline"}
               :completion {:menu {:auto_show true}}}
     :appearance {:nerd_font_variant "normal"
                  ;; Strict typographic ASCII kind indicators (zero colorful icons)
                  :kind_icons {:Text          "[tx]"
                               :Method        "[mt]"
                               :Function      "[fn]"
                               :Constructor   "[ct]"
                               :Field         "[fd]"
                               :Variable      "[vr]"
                               :Class         "[cl]"
                               :Interface     "[if]"
                               :Module        "[md]"
                               :Property      "[pr]"
                               :Unit          "[un]"
                               :Value         "[vl]"
                               :Enum          "[en]"
                               :Keyword       "[kw]"
                               :Snippet       "[sn]"
                               :Color         "[bw]"
                               :File          "[fl]"
                               :Reference     "[rf]"
                               :Folder        "[dr]"
                               :EnumMember    "[em]"
                               :Constant      "[cn]"
                               :Struct        "[st]"
                               :Event         "[ev]"
                               :Operator      "[op]"
                               :TypeParameter "[tp]"}}
     :sources {:default [:lsp :path :snippets :buffer]}
     :completion {:ghost_text {:enabled true}
                  :menu {:border "single"
                         :draw menu-draw}
                  :documentation {:auto_show true
                                  :auto_show_delay_ms 120
                                  :window {:border "single"}}}
     :signature {:enabled true
                 :window {:border "single"}}}))

(local (ok-pairs blink-pairs) (pcall require :blink.pairs))
(when ok-pairs
  (blink-pairs.setup
    {:mappings {:enabled true}
     :highlights {:enabled true
                  :groups ["BlinkPairsOrange" "BlinkPairsPurple" "BlinkPairsBlue"]}}))

(local (ok-indent blink-indent) (pcall require :blink.indent))
(when ok-indent
  (blink-indent.setup
    {:static {:enabled true :char "│" :highlights ["BlinkIndent"]}
     :scope  {:enabled true :char "│" :highlights ["BlinkIndentScope"]}}))
