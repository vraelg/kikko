# Julia — Genie.jl Web Starter (`genie`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/genie ~/workspace/my-genie-app
cd ~/workspace/my-genie-app
```

## Run Inside Guest VM (`languages.julia = true`)

```bash
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=. app.jl
# Listening on http://0.0.0.0:8000 (GET / and GET /healthz)
```
