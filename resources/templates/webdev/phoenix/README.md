# Elixir — Phoenix + Bandit Starter (`phoenix`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/phoenix ~/workspace/my-phoenix-app
cd ~/workspace/my-phoenix-app
```

## Run Inside Guest VM (`languages.elixir = true`)

```bash
mix local.hex --force && mix local.rebar --force
mix deps.get
mix phx.server
# Listening on http://0.0.0.0:4000 (GET / and GET /healthz)
```
