# Python — FastAPI + Uvicorn Starter (`fastapi`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/fastapi ~/workspace/my-fastapi-app
cd ~/workspace/my-fastapi-app
```

## Run Inside Guest VM (`languages.python = true`)

```bash
uv run uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload
# Listening on http://0.0.0.0:8000 (GET /, GET /healthz, and GET /docs)
```
