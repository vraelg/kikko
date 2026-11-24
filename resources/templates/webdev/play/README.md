# Scala 3 — Play Framework 3 Starter (`play`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/play ~/workspace/my-play-app
cd ~/workspace/my-play-app
```

## Run Inside Guest VM (`languages.scala = true`)

```bash
sbt "run -Dhttp.address=0.0.0.0 -Dhttp.port=9000"
# Listening on http://0.0.0.0:9000 (GET / and GET /healthz)
```
