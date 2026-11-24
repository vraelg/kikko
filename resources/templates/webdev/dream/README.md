# OCaml — Dream Web Starter (`dream`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/dream ~/workspace/my-dream-app
cd ~/workspace/my-dream-app
```

## Run Inside Guest VM (`languages.ocaml = true`)

```bash
opam init -y --bare --disable-sandboxing
opam switch create . 5.2.1 --deps-only -y
opam exec -- dune exec kikko_dream_app
# Listening on http://0.0.0.0:8080 (GET / and GET /healthz)
```
