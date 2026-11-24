# Lua — Lapis Web Starter (`lapis`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/lapis ~/workspace/my-lapis-app
cd ~/workspace/my-lapis-app
```

## Run Inside Guest VM (`languages.lua = true`, `domains.webdev = true`)

```bash
luarocks install --local lapis
~/.luarocks/bin/lapis server
# Listening on http://0.0.0.0:8080 (GET / and GET /healthz)
```
