# Java — Eclipse Vert.x 4 Reactive Web Starter (`vertx`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/vertx ~/workspace/my-vertx-app
cd ~/workspace/my-vertx-app
```

## Run Inside Guest VM (`languages.java = true`, `domains.webdev = true`)

```bash
mvn compile exec:java
# Listening on http://0.0.0.0:8888 (GET / and GET /healthz)
```
