# Perl — Mojolicious Web Starter (`mojolicious`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/mojolicious ~/workspace/my-mojo-app
cd ~/workspace/my-mojo-app
```

## Run Inside Guest VM (`languages.perl = true`, `domains.webdev = true`)

```bash
morbo -l http://0.0.0.0:3000 app.pl
# Listening on http://0.0.0.0:3000 (GET / and GET /healthz)
```
