from fastapi import FastAPI
from fastapi.responses import PlainTextResponse

app = FastAPI(title="Kikko FastAPI Starter")

@app.get("/")
async def root() -> dict[str, str]:
    return {"service": "kikko-fastapi", "status": "ok"}

@app.get("/healthz", response_class=PlainTextResponse)
async def healthz() -> str:
    return "ok"
