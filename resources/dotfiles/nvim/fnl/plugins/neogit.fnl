(local (ok neogit) (pcall require :neogit))
(when ok
  (neogit.setup
    {:disable_signs false
     :disable_hint true
     :disable_context_highlighting false
     :graph_style "unicode"
     :signs {:hunk    ["▸" "▾"]
             :item    ["▸" "▾"]
             :section ["▸" "▾"]}
     :integrations {:diffview true}}))
