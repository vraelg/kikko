# Java — Spring Boot 3 Starter (`spring-boot`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/spring-boot ~/workspace/my-spring-app
cd ~/workspace/my-spring-app
```

## Run Inside Guest VM (`languages.java = true`, `domains.webdev = true`)

```bash
mvn spring-boot:run
# Listening on http://0.0.0.0:8080 (GET / and GET /healthz)
```
