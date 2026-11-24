local config = require("lapis.config")
config("development", {
  server = "cqueues",
  bind_host = "0.0.0.0",
  port = 8080
})
