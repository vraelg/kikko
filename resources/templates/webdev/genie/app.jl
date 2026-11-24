using Genie, Genie.Router, Genie.Renderer.Json

route("/") do
  json(Dict("service" => "kikko-genie", "status" => "ok"))
end

route("/healthz") do
  "ok"
end

Genie.config.run_as_server = true
up(8000, "0.0.0.0", async = false)
