local lapis = require("lapis")
local app = lapis.Application()

app:get("/", function()
  return { json = { service = "kikko-lapis", status = "ok" } }
end)

app:get("/healthz", function()
  return { layout = false, "ok" }
end)

return app
