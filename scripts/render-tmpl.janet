#!/usr/bin/env janet
# scripts/render-tmpl.janet
# Zero-dependency build-time & verification template renderer replacing Go `gomplate`.
# Implements `<% ... %>` / `<%- ... -%>` delimiters, `if`/`else if`/`else`/`range`/`end`,
# expressions (`not`, `and`, `or`, `eq`, `ne`, `gt`, `lt`, `len`, `.path`, `$.path`, `.`),
# and fail-closed `--missing-key error` parity using Kikko's existing `janet` runtime.
#
# Usage:
#   janet scripts/render-tmpl.janet --context <file.json> --file <in.tmpl> --out <out>
#   janet scripts/render-tmpl.janet --context <file.json> --tree <dir>
#   janet scripts/render-tmpl.janet --self-test

(import ./lib/json)

(def- missing-sentinel :__kikko_tmpl_missing__)

(defn- map-like?
  [v]
  (or (table? v) (struct? v)))

(defn- truthy-go?
  "Go `text/template` truthiness: false, nil, JSON null (`:null`), 0, empty string, and empty collections are falsy."
  [v]
  (cond
    (nil? v) false
    (= v :null) false
    (= v false) false
    (= v 0) false
    (string? v) (> (length v) 0)
    (indexed? v) (> (length v) 0)
    (map-like? v) (> (length v) 0)
    true))

(defn- format-val
  [v]
  (cond
    (or (nil? v) (= v :null)) ""
    (string? v) v
    (boolean? v) (if v "true" "false")
    (number? v) (if (= v (math/floor v)) (string/format "%.0f" v) (string v))
    (string v)))

(defn- lookup-path
  [ctx segments src-label]
  (var cur ctx)
  (each seg segments
    (when (not (map-like? cur))
      (error (string src-label ": cannot index '." seg "' on non-object value")))
    (def v (get cur seg missing-sentinel))
    (when (= v missing-sentinel)
      (error (string src-label ": missing template key '." (string/join segments ".") "'")))
    (set cur v))
  cur)

(defn- trim-right-ws
  [s]
  (var i (length s))
  (while (and (> i 0)
              (let [b (get s (- i 1))]
                (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\r")) (= b (chr "\n")))))
    (-- i))
  (string/slice s 0 i))

(defn- trim-left-ws
  [s]
  (var i 0)
  (def n (length s))
  (while (and (< i n)
              (let [b (get s i)]
                (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\r")) (= b (chr "\n")))))
    (++ i))
  (string/slice s i))

(defn- find-tag-close
  "Locate the closing `%>` of a template tag starting at `start`, ignoring `%>` inside quoted string literals."
  [src start]
  (def n (length src))
  (var i start)
  (var in-dq false)
  (var in-bt false)
  (var found nil)
  (while (< i n)
    (def b (get src i))
    (cond
      in-dq
      (cond
        (and (= b (chr "\\")) (< (+ i 1) n)) (+= i 2)
        (= b (chr "\"")) (do (set in-dq false) (++ i))
        (++ i))

      in-bt
      (if (= b (chr "`"))
        (do (set in-bt false) (++ i))
        (++ i))

      (= b (chr "\""))
      (do (set in-dq true) (++ i))

      (= b (chr "`"))
      (do (set in-bt true) (++ i))

      (and (= b (chr "%")) (< (+ i 1) n) (= (get src (+ i 1)) (chr ">")))
      (do (set found i) (break))

      (++ i)))
  found)

(defn- tokenize-template
  "Split template source into `[:text str]` and `[:tag str]` tokens honoring `<%-` and `-%>`."
  [src src-label]
  (def toks @[])
  (def n (length src))
  (var pos 0)
  (var trim-next-left false)
  (while (< pos n)
    (def open (string/find "<%" src pos))
    (if (nil? open)
      (do
        (var lit (string/slice src pos))
        (when trim-next-left
          (set lit (trim-left-ws lit))
          (set trim-next-left false))
        (when (> (length lit) 0)
          (array/push toks [:text lit]))
        (break))
      (do
        (def close (find-tag-close src (+ open 2)))
        (when (nil? close)
          (error (string src-label ": unclosed '<%' template delimiter")))
        (var lit (string/slice src pos open))
        (when trim-next-left
          (set lit (trim-left-ws lit))
          (set trim-next-left false))
        (var inner-start (+ open 2))
        (var inner-end close)
        (when (and (< inner-start inner-end) (= (get src inner-start) (chr "-")))
          (set lit (trim-right-ws lit))
          (++ inner-start))
        (when (and (< inner-start inner-end) (= (get src (- inner-end 1)) (chr "-")))
          (set trim-next-left true)
          (-- inner-end))
        (when (> (length lit) 0)
          (array/push toks [:text lit]))
        (array/push toks [:tag (string/trim (string/slice src inner-start inner-end))])
        (set pos (+ close 2)))))
  toks)

(defn- lex-expr
  "Tokenize a template action expression into `(`, `)`, quoted strings, numbers, paths, and identifiers."
  [expr src-label]
  (def out @[])
  (def n (length expr))
  (var i 0)
  (while (< i n)
    (def b (get expr i))
    (cond
      (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\r")) (= b (chr "\n")))
      (++ i)

      (= b (chr "("))
      (do (array/push out :lparen) (++ i))

      (= b (chr ")"))
      (do (array/push out :rparen) (++ i))

      (= b (chr "\""))
      (do
        (++ i)
        (def sb @"")
        (while (and (< i n) (not= (get expr i) (chr "\"")))
          (if (and (= (get expr i) (chr "\\")) (< (+ i 1) n))
            (do
              (++ i)
              (def esc (get expr i))
              (case esc
                (chr "n") (buffer/push-byte sb (chr "\n"))
                (chr "t") (buffer/push-byte sb (chr "\t"))
                (chr "r") (buffer/push-byte sb (chr "\r"))
                (buffer/push-byte sb esc))
              (++ i))
            (do
              (buffer/push-byte sb (get expr i))
              (++ i))))
        (when (>= i n)
          (error (string src-label ": unterminated string literal in template expression")))
        (++ i)
        (array/push out [:str (string sb)]))

      (do
        (def start i)
        (while (and (< i n)
                    (let [c (get expr i)]
                      (not (or (= c (chr " ")) (= c (chr "\t")) (= c (chr "\r"))
                               (= c (chr "\n")) (= c (chr "(")) (= c (chr ")")) (= c (chr "\""))))))
          (++ i))
        (def raw (string/slice expr start i))
        (cond
          (= raw "true")  (array/push out [:lit true])
          (= raw "false") (array/push out [:lit false])
          (let [num (scan-number raw)]
            (if (number? num)
              (array/push out [:lit num])
              (array/push out [:sym raw])))))))
  out)

(defn- parse-expr-list
  [etoks idx end-tok src-label]
  (def items @[])
  (var i idx)
  (def n (length etoks))
  (while (< i n)
    (def t (get etoks i))
    (cond
      (= t end-tok)
      (break)

      (= t :lparen)
      (do
        (def [sub next-i] (parse-expr-list etoks (+ i 1) :rparen src-label))
        (when (or (>= next-i n) (not= (get etoks next-i) :rparen))
          (error (string src-label ": unclosed '(' in template expression")))
        (array/push items [:call sub])
        (set i (+ next-i 1)))

      (= t :rparen)
      (error (string src-label ": unexpected ')' in template expression"))

      (do
        (array/push items t)
        (++ i))))
  [items i])

(defn- eval-expr-items
  [items root-ctx cur-ctx src-label]
  (when (= (length items) 0)
    (error (string src-label ": empty template expression")))

  (defn eval-atom [node]
    (case (first node)
      :lit (get node 1)
      :str (get node 1)
      :call (eval-expr-items (get node 1) root-ctx cur-ctx src-label)
      :sym
      (let [sym (get node 1)]
        (cond
          (= sym ".") cur-ctx
          (= sym "$") root-ctx
          (string/has-prefix? "$." sym)
          (lookup-path root-ctx (string/split "." (string/slice sym 2)) src-label)
          (string/has-prefix? "." sym)
          (lookup-path cur-ctx (string/split "." (string/slice sym 1)) src-label)
          (error (string src-label ": unknown template identifier '" sym "'"))))
      (error (string src-label ": unexpected expression node"))))

  (def head (first items))
  (if (and (= (first head) :sym)
           (let [s (get head 1)]
             (or (= s "not") (= s "and") (= s "or") (= s "eq") (= s "ne")
                 (= s "gt") (= s "lt") (= s "ge") (= s "le") (= s "len"))))
    (let [op (get head 1)
          args (array/slice items 1)]
      (case op
        "not" (not (truthy-go? (eval-atom (get args 0))))
        "len" (let [v (eval-atom (get args 0))]
                (if (or (string? v) (indexed? v) (map-like? v)) (length v) 0))
        "and"
        (do
          (var last-v true)
          (each a args
            (set last-v (eval-atom a))
            (when (not (truthy-go? last-v)) (break)))
          last-v)
        "or"
        (do
          (var last-v false)
          (each a args
            (set last-v (eval-atom a))
            (when (truthy-go? last-v) (break)))
          last-v)
        "eq"
        (let [lhs (eval-atom (get args 0))]
          (truthy? (some |(= lhs (eval-atom $)) (array/slice args 1))))
        "ne"
        (not= (eval-atom (get args 0)) (eval-atom (get args 1)))
        "gt" (> (eval-atom (get args 0)) (eval-atom (get args 1)))
        "lt" (< (eval-atom (get args 0)) (eval-atom (get args 1)))
        "ge" (>= (eval-atom (get args 0)) (eval-atom (get args 1)))
        "le" (<= (eval-atom (get args 0)) (eval-atom (get args 1)))))
    (if (= (length items) 1)
      (eval-atom head)
      (error (string src-label ": unsupported multi-token template expression")))))

(defn- eval-expr-str
  [expr-str root-ctx cur-ctx src-label]
  (def etoks (lex-expr expr-str src-label))
  (def [items _] (parse-expr-list etoks 0 nil src-label))
  (eval-expr-items items root-ctx cur-ctx src-label))

(defn- split-tag-keyword
  "Return `[kw rest]` if `tag` begins with keyword `if`, `range`, or `else if` followed by whitespace; else nil."
  [tag]
  (def n (length tag))
  (defn ws-at? [p]
    (and (< p n)
         (let [b (get tag p)]
           (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\n")) (= b (chr "\r"))))))
  (cond
    (and (string/has-prefix? "if" tag) (ws-at? 2))
    [:if (string/trim (string/slice tag 2))]

    (and (string/has-prefix? "range" tag) (ws-at? 5))
    [:range (string/trim (string/slice tag 5))]

    (and (string/has-prefix? "else" tag) (ws-at? 4))
    (let [after-else (string/trim (string/slice tag 4))]
      (if (and (string/has-prefix? "if" after-else)
               (> (length after-else) 2)
               (let [b (get after-else 2)]
                 (or (= b (chr " ")) (= b (chr "\t")) (= b (chr "\n")) (= b (chr "\r")))))
        [:else-if (string/trim (string/slice after-else 2))]
        nil))

    nil))

(defn- parse-block
  "Parse tokens starting at `idx` until reaching one of `stop-kinds`."
  [toks idx stop-kinds src-label]
  (def nodes @[])
  (var i idx)
  (def n (length toks))
  (var matched-term nil)
  (while (< i n)
    (def tok (get toks i))
    (if (= (first tok) :text)
      (do
        (array/push nodes tok)
        (++ i))
      (let [tag (get tok 1)
            kw-pair (split-tag-keyword tag)]
        (cond
          (or (= tag "end") (= tag "else") (and kw-pair (= (first kw-pair) :else-if)))
          (let [kw (cond (= tag "end") :end (= tag "else") :else :else-if)]
            (if (get stop-kinds kw)
              (do
                (set matched-term [nodes i kw (if kw-pair (get kw-pair 1) tag)])
                (break))
              (error (string src-label ": unexpected '<% " tag " %>'"))))

          (and kw-pair (= (first kw-pair) :if))
          (do
            (def branches @[])
            (var cur-cond (get kw-pair 1))
            (var cur-i (+ i 1))
            (var else-body nil)
            (while true
              (def [body next-i term term-cond]
                (parse-block toks cur-i {:end true :else true :else-if true} src-label))
              (array/push branches [cur-cond body])
              (case term
                :end
                (do (set i (+ next-i 1)) (break))

                :else-if
                (do
                  (set cur-cond term-cond)
                  (set cur-i (+ next-i 1)))

                :else
                (do
                  (def [ebody end-i _ _] (parse-block toks (+ next-i 1) {:end true} src-label))
                  (set else-body ebody)
                  (set i (+ end-i 1))
                  (break))

                (error (string src-label ": unclosed '<% if ... %>' block"))))
            (array/push nodes [:if branches else-body]))

          (and kw-pair (= (first kw-pair) :range))
          (do
            (def expr (get kw-pair 1))
            (def [body next-i term _] (parse-block toks (+ i 1) {:end true :else true} src-label))
            (var else-body nil)
            (case term
              :end (set i (+ next-i 1))
              :else
              (do
                (def [ebody end-i _ _] (parse-block toks (+ next-i 1) {:end true} src-label))
                (set else-body ebody)
                (set i (+ end-i 1)))
              (error (string src-label ": unclosed '<% range ... %>' block")))
            (array/push nodes [:range expr body else-body]))

          (do
            (array/push nodes [:expr tag])
            (++ i))))))
  (if matched-term
    matched-term
    (do
      (when (> (length stop-kinds) 0)
        (error (string src-label ": unclosed template block (missing '<% end %>')")))
      [nodes i nil nil])))

(defn- eval-nodes
  [nodes root-ctx cur-ctx out-buf src-label]
  (each node nodes
    (case (first node)
      :text (buffer/push-string out-buf (get node 1))
      :expr (buffer/push-string out-buf (format-val (eval-expr-str (get node 1) root-ctx cur-ctx src-label)))
      :if
      (let [branches (get node 1)
            else-body (get node 2)]
        (var matched false)
        (each [cond-str body] branches
          (when (truthy-go? (eval-expr-str cond-str root-ctx cur-ctx src-label))
            (eval-nodes body root-ctx cur-ctx out-buf src-label)
            (set matched true)
            (break)))
        (when (and (not matched) else-body)
          (eval-nodes else-body root-ctx cur-ctx out-buf src-label)))
      :range
      (let [expr (get node 1)
            body (get node 2)
            else-body (get node 3)
            seq (eval-expr-str expr root-ctx cur-ctx src-label)]
        (cond
          (and (indexed? seq) (> (length seq) 0))
          (each elem seq
            (eval-nodes body root-ctx elem out-buf src-label))

          (and (map-like? seq) (> (length seq) 0))
          (each k (sorted (keys seq))
            (eval-nodes body root-ctx (get seq k) out-buf src-label))

          else-body
          (eval-nodes else-body root-ctx cur-ctx out-buf src-label))))))

(defn render-template
  "Render template string `src` with decoded JSON context `ctx`."
  [src ctx &opt src-label]
  (def lbl (or src-label "<template>"))
  (def toks (tokenize-template src lbl))
  (def [ast _ _ _] (parse-block toks 0 {} lbl))
  (def out @"")
  (eval-nodes ast ctx ctx out lbl)
  (string out))

(defn- walk-tmpl-files
  [dir out]
  (each ent (sorted (os/dir dir))
    (def full (string dir "/" ent))
    (def st (os/lstat full))
    (when st
      (case (get st :mode)
        :directory (walk-tmpl-files full out)
        :file (when (string/has-suffix? ".tmpl" ent) (array/push out full))))))

(defn- run-self-test
  []
  (def ctx {"a" true "b" false "name" "kikko" "port" 22
            "nested" {"x" "ok"} "items" [{"id" "one"} {"id" "two"}] "empty" []})
  (assert (= (render-template "hi <% .name %>:<% .port %>" ctx) "hi kikko:22") "basic interpolation failed")
  (assert (= (render-template "A\n<%- if .a %>\nYES\n<%- end %>\nB" ctx) "A\nYES\nB") "left whitespace trim failed")
  (assert (= (render-template "<% if not .b -%>\nOK\n<% end -%>\nZ" ctx) "OK\nZ") "right whitespace trim failed")
  (assert (= (render-template "<% if eq .nested.x \"ok\" %>1<% else if .a %>2<% else %>3<% end %>" ctx) "1") "eq/else-if failed")
  (assert (= (render-template "<% if and .a (not .b) (gt (len .items) 1) %>Y<% end %>" ctx) "Y") "nested and/not/gt/len failed")
  (assert (= (render-template "<% range .items %>[<% .id %>|<% $.name %>]<% end %>" ctx) "[one|kikko][two|kikko]") "range + root $ failed")
  (assert (= (render-template "<% range .empty %>X<% else %>EMPTY<% end %>" ctx) "EMPTY") "range else failed")
  (def null-ctx (json/decode "{\"n\": null, \"s\": \"x%>y\"}"))
  (assert (= (render-template "[<% .n %>]<% if .n %>T<% else %>F<% end %>" null-ctx) "[]F") "JSON null must be falsy and render empty")
  (assert (= (render-template "<% if eq .s \"x%>y\" %>MATCH<% end %>" null-ctx) "MATCH") "quoted '%>' inside tag failed")
  (assert (= (render-template "<% if\t.a %>OK<% end %>" ctx) "OK") "tab whitespace after if failed")
  (var missing-failed false)
  (try (render-template "<% .doesNotExist %>" ctx "test") ([_] (set missing-failed true)))
  (assert missing-failed "missing key must fail closed")
  (print "render-tmpl.janet self-test passed")
  0)

(defn main
  [& args]
  (when (truthy? (find |(= $ "--self-test") args))
    (os/exit (run-self-test)))
  (var ctx-path nil)
  (var in-file nil)
  (var out-file nil)
  (var tree-dir nil)
  (var i 1)
  (while (< i (length args))
    (def a (get args i))
    (cond
      (= a "--context") (do (++ i) (set ctx-path (get args i)))
      (= a "--file")    (do (++ i) (set in-file (get args i)))
      (= a "--out")     (do (++ i) (set out-file (get args i)))
      (= a "--tree")    (do (++ i) (set tree-dir (get args i)))
      (do (eprint "render-tmpl.janet: unknown argument: " a) (os/exit 2)))
    (++ i))
  (when (nil? ctx-path)
    (eprint "Usage: render-tmpl.janet --context <file.json> (--tree <dir> | --file <in> --out <out>)")
    (os/exit 2))
  (def ctx (json/decode (slurp ctx-path)))
  (cond
    tree-dir
    (let [files @[]]
      (walk-tmpl-files tree-dir files)
      (each f files
        (def dst (string/slice f 0 (- (length f) 5)))
        (spit dst (render-template (slurp f) ctx f))
        (os/rm f)))

    (and in-file out-file)
    (spit out-file (render-template (slurp in-file) ctx in-file))

    (do
      (eprint "render-tmpl.janet: specify either --tree <dir> or --file <in> --out <out>")
      (os/exit 2)))
  0)
