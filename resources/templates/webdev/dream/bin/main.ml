let () =
  Dream.run ~interface:"0.0.0.0" ~port:8080
  @@ Dream.logger
  @@ Dream.router [
    Dream.get "/" (fun _ ->
      Dream.json "{\"service\":\"kikko-dream\",\"status\":\"ok\"}");
    Dream.get "/healthz" (fun _ ->
      Dream.respond "ok");
  ]
