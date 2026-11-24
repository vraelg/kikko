# janet

> Lightweight functional and imperative Lisp scripting language and bytecode VM.

- Execute a Janet script (such as Kikko's verification suite):

`janet {{./scripts/verify.janet}}`

- Start an interactive Janet REPL:

`janet`

- Evaluate a one-line Janet expression:

`janet -e '{{(pp (+ 1 2 3))}}'`

- Syntax-check / compile-check a script without executing runtime side effects:

`janet -k {{script.janet}}`
