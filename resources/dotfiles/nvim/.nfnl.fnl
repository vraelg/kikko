{:compiler-options {:correlate false}
 :source-file-patterns ["fnl/**/*.fnl"]
 :fnl-path->lua-path (fn [path]
                       (string.gsub path "^fnl/" "lua/"))}
