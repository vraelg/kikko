# scripts/lib/json.janet
# Zero-dependency RFC 8259 JSON encoder & PEG decoder for Kikko verification
# and Antigravity hook scripts.

(defn- codepoint-to-utf8
  "Encode a Unicode scalar value (0..0x10FFFF) as a UTF-8 string."
  [cp]
  (cond
    (< cp 0x80)
    (string/from-bytes cp)

    (< cp 0x800)
    (string/from-bytes
      (bor 0xC0 (brshift cp 6))
      (bor 0x80 (band cp 0x3F)))

    (< cp 0x10000)
    (string/from-bytes
      (bor 0xE0 (brshift cp 12))
      (bor 0x80 (band (brshift cp 6) 0x3F))
      (bor 0x80 (band cp 0x3F)))

    (string/from-bytes
      (bor 0xF0 (brshift cp 18))
      (bor 0x80 (band (brshift cp 12) 0x3F))
      (bor 0x80 (band (brshift cp 6) 0x3F))
      (bor 0x80 (band cp 0x3F)))))

(defn- unescape-json-string
  "Unescape the body of a JSON string literal (without surrounding quotes)."
  [raw]
  (def buf @"")
  (def len (length raw))
  (var i 0)
  (while (< i len)
    (def b (get raw i))
    (if (not= b (chr "\\"))
      (do
        (buffer/push-byte buf b)
        (++ i))
      (do
        (++ i)
        (when (>= i len)
          (error "Invalid JSON string: trailing backslash"))
        (def esc (get raw i))
        (++ i)
        (case esc
          (chr "\"") (buffer/push-byte buf (chr "\""))
          (chr "\\") (buffer/push-byte buf (chr "\\"))
          (chr "/")  (buffer/push-byte buf (chr "/"))
          (chr "b")  (buffer/push-byte buf 8)
          (chr "f")  (buffer/push-byte buf 12)
          (chr "n")  (buffer/push-byte buf 10)
          (chr "r")  (buffer/push-byte buf 13)
          (chr "t")  (buffer/push-byte buf 9)
          (chr "u")
          (do
            (when (> (+ i 4) len)
              (error "Invalid JSON \\uXXXX escape"))
            (def hex1 (string/slice raw i (+ i 4)))
            (def cp1 (scan-number (string "0x" hex1)))
            (when (nil? cp1)
              (error (string "Invalid JSON hex escape: \\u" hex1)))
            (+= i 4)
            (if (and (>= cp1 0xD800) (<= cp1 0xDBFF)
                     (<= (+ i 6) len)
                     (= (string/slice raw i (+ i 2)) "\\u"))
              (do
                (def hex2 (string/slice raw (+ i 2) (+ i 6)))
                (def cp2 (scan-number (string "0x" hex2)))
                (if (and cp2 (>= cp2 0xDC00) (<= cp2 0xDFFF))
                  (do
                    (+= i 6)
                    (def full-cp (+ 0x10000
                                    (blshift (- cp1 0xD800) 10)
                                    (- cp2 0xDC00)))
                    (buffer/push-string buf (codepoint-to-utf8 full-cp)))
                  (buffer/push-string buf (codepoint-to-utf8 cp1))))
              (buffer/push-string buf (codepoint-to-utf8 cp1))))
          (error (string "Invalid JSON escape character: " (string/from-bytes esc)))))))
  (string buf))

(defn- make-object
  [& kvs]
  (def tbl @{})
  (var i 0)
  (while (< i (length kvs))
    (put tbl (get kvs i) (get kvs (+ i 1)))
    (+= i 2))
  tbl)

(defn- make-array
  [& items]
  (array ;items))

(def- json-peg
  (peg/compile
    ~{:ws (any (set " \t\r\n"))
      :hex (range "09" "af" "AF")
      :esc (* "\\" (+ (set "\"\\/bfnrt") (* "u" :hex :hex :hex :hex)))
      :char (+ :esc (* (not (set "\"\\")) (range "\x20\xff")))
      :string (* "\"" (/ '(any :char) ,unescape-json-string) "\"")
      :int (+ "0" (* (range "19") (any (range "09"))))
      :frac (* "." (some (range "09")))
      :exp (* (set "eE") (? (set "+-")) (some (range "09")))
      :number (/ '(* (? "-") :int (? :frac) (? :exp)) ,scan-number)
      :true (* "true" (constant true))
      :false (* "false" (constant false))
      :null (* "null" (constant :null))
      :array (* "[" :ws
                (/ (? (* :value (any (* :ws "," :ws :value)))) ,make-array)
                :ws "]")
      :member (* :string :ws ":" :ws :value)
      :object (* "{" :ws
                 (/ (? (* :member (any (* :ws "," :ws :member)))) ,make-object)
                 :ws "}")
      :value (+ :object :array :string :number :true :false :null)
      :main (* :ws :value :ws -1)}))

(defn decode
  "Parse an RFC 8259 JSON string into Janet tables, arrays, strings, numbers, booleans, and :null."
  [src]
  (def m (peg/match json-peg src))
  (when (nil? m)
    (error "Failed to parse JSON input"))
  (first m))

(defn- encode-into
  [buf val]
  (cond
    (or (nil? val) (= val :null))
    (buffer/push-string buf "null")

    (= val true)
    (buffer/push-string buf "true")

    (= val false)
    (buffer/push-string buf "false")

    (number? val)
    (if (or (nan? val) (= val math/inf) (= val math/-inf))
      (buffer/push-string buf "null")
      (buffer/push-string buf (string val)))

    (or (string? val) (symbol? val) (keyword? val))
    (do
      (def s (string val))
      (buffer/push-byte buf (chr "\""))
      (each b s
        (cond
          (= b (chr "\"")) (buffer/push-string buf "\\\"")
          (= b (chr "\\")) (buffer/push-string buf "\\\\")
          (= b 8)          (buffer/push-string buf "\\b")
          (= b 12)         (buffer/push-string buf "\\f")
          (= b 10)         (buffer/push-string buf "\\n")
          (= b 13)         (buffer/push-string buf "\\r")
          (= b 9)          (buffer/push-string buf "\\t")
          (< b 0x20)       (buffer/push-string buf (string/format "\\u%04x" b))
          (buffer/push-byte buf b)))
      (buffer/push-byte buf (chr "\"")))

    (or (tuple? val) (array? val))
    (do
      (buffer/push-byte buf (chr "["))
      (for i 0 (length val)
        (when (> i 0) (buffer/push-byte buf (chr ",")))
        (encode-into buf (get val i)))
      (buffer/push-byte buf (chr "]")))

    (or (table? val) (struct? val))
    (do
      (buffer/push-byte buf (chr "{"))
      (def entries (sort-by |(string (first $)) (pairs val)))
      (var first-pair true)
      (each [k raw-v] entries
        (when (not first-pair)
          (buffer/push-byte buf (chr ",")))
        (set first-pair false)
        (encode-into buf (string k))
        (buffer/push-byte buf (chr ":"))
        (encode-into buf raw-v))
      (buffer/push-byte buf (chr "}")))

    (error (string "Unsupported value type for JSON encoding: " (type val)))))

(defn encode
  "Serialize a Janet value into a compact RFC 8259 JSON string."
  [val]
  (def buf @"")
  (encode-into buf val)
  (string buf))
